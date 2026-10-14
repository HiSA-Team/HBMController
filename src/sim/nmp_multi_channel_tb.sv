`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

// ---------------------------------------------------------------------------
// nmp_multi_channel_tb - two engines on two channels of HBM_controller_top.
//
// It answers the question the single-channel testbench cannot: what happens to
// per-head throughput when more than one engine is running, and how do you get
// channel parallelism when there are FEWER independent KV streams than
// channels. Two modes, picked with a plusarg:
//
//   +mode=solo    only channel 0 runs, the same head as +mode=indep. This is
//                 the baseline: comparing "two channels" against a run of the
//                 SINGLE-channel testbench would mix in a different preload and
//                 a different refresh phase, so the reference has to come from
//                 this same testbench.
//
//   +mode=indep   channel 0 and channel 1 each run a COMPLETE head over the
//                 same S tokens, on their own copy of the KV cache. This is
//                 the "batch spread across channels" case: two sequences, or
//                 two KV heads of the same layer, one per channel. Nothing is
//                 shared between them by construction (port, arbiters, CAS
//                 RAMs and read returns are all per channel) and the point of
//                 the run is to MEASURE that, instead of assuming it. Each
//                 channel must reproduce the single-channel cycle count.
//
//   +mode=split   ONE head, S tokens, striped across the two channels:
//                 channel 0 takes tokens 0..S/2-1, channel 1 takes the rest.
//                 Each engine ends with its own (o~, l, m) over its slice and
//                 the testbench merges them the way a host would. This is what
//                 the (o~, l, m) interface is FOR: it is the only way to use
//                 all the channels when a layer has one KV stream, as MQA and
//                 MLA do, without needing a batch at all.
//
// Why both matter: within one layer the parallelism available is n_kv * B.
// With MHA (n_kv = 32) one sequence already fills 16 channels; with MQA or MLA
// (n_kv = 1) a single sequence has ONE stream, so either the batch provides the
// channels or the stream is striped. +mode=split shows the striping works and
// costs nothing.
//
// Stimulus: the same files as nmp_head_engine_tb, generated for the FULL S.
// In split mode the reference nmp_ref.hex is the full head, so the merge of the
// two halves has to reproduce it - that is the check.
//
//   [TB] ...              progress          [TB STAT] ... per-channel cycles
//   [TB CHECK] ...        comparisons       [TB SUMMARY] RESULT: PASS|FAIL
// ---------------------------------------------------------------------------

module nmp_multi_channel_tb;

    localparam int    N_CHANNELS    = 16;      // the PHY is built for 16
    localparam int    NCH           = 2;       // ... we drive at most two
    localparam int    REQ_ID_W      = P_REQ_ID_WIDTH;
    localparam int    MAX_S         = P_NMP_MAX_SEQ_LEN;
    localparam int    MAX_BLK       = MAX_S * P_NMP_BLK_PER_ROW;
    localparam logic [P_NMP_BLK_ADDR_WIDTH-1:0] BASE_K_BLK = 24'h000000;
    localparam logic [P_NMP_BLK_ADDR_WIDTH-1:0] BASE_V_BLK = 24'h010000;
    localparam int    SETTLE_CYCLES = 500;
    localparam real   REL_TOL       = 1.0e-3;
    localparam real   ABS_TOL       = 1.0e-4;
    localparam int    RUN_TIMEOUT   = 4_000_000;

reg HBM_REF_CLK_0, ARESET_N_0, APB_PCLK, APB_PRESET_N;

initial HBM_REF_CLK_0 = 1'b0;
always  HBM_REF_CLK_0 = #5000.00 ~HBM_REF_CLK_0;
initial APB_PCLK      = 1'b0;
always  APB_PCLK      = #(10000/2.0) ~APB_PCLK;
initial begin APB_PRESET_N = 1'b0; #4700ns; APB_PRESET_N = 1'b1; end
initial begin ARESET_N_0   = 1'b0; #4700ns; ARESET_N_0   = 1'b1; end

////////////////////////////////////////////////////////////////////////////////
// DUT interface
////////////////////////////////////////////////////////////////////////////////
logic clk_450 [0:N_CHANNELS-1];

logic [31:0]         req_address_ps0      [0:N_CHANNELS-1];
logic [1:0]          req_request_ps0      [0:N_CHANNELS-1];
logic [255:0]        req_write_data_ps0   [0:N_CHANNELS-1];
logic [REQ_ID_W-1:0] req_id_ps0           [0:N_CHANNELS-1];
logic                req_valid_ps0        [0:N_CHANNELS-1];
wire                 req_ready_ps0        [0:N_CHANNELS-1];
logic [31:0]         req_address_ps1      [0:N_CHANNELS-1];
logic [1:0]          req_request_ps1      [0:N_CHANNELS-1];
logic [255:0]        req_write_data_ps1   [0:N_CHANNELS-1];
logic [REQ_ID_W-1:0] req_id_ps1           [0:N_CHANNELS-1];
logic                req_valid_ps1        [0:N_CHANNELS-1];
wire                 req_ready_ps1        [0:N_CHANNELS-1];
wire                 reset_hbm_controller [0:N_CHANNELS-1];
wire                 hbm_cattrip_output;

wire                 rd_data_valid_ps0    [0:N_CHANNELS-1];
wire                 rd_data_valid_ps1    [0:N_CHANNELS-1];
wire [REQ_ID_W-1:0]  rd_data_req_id_ps0   [0:N_CHANNELS-1];
wire [255:0]         rd_data_ps0          [0:N_CHANNELS-1];
wire [REQ_ID_W-1:0]  rd_data_req_id_ps1   [0:N_CHANNELS-1];
wire [255:0]         rd_data_ps1          [0:N_CHANNELS-1];

////////////////////////////////////////////////////////////////////////////////
// Per-channel port ownership: testbench (preload) or engine
////////////////////////////////////////////////////////////////////////////////
logic                tb_owns_port [0:NCH-1];

logic [31:0]         tb_address   [0:NCH-1];
logic [255:0]        tb_data      [0:NCH-1];
logic [1:0]          tb_request   [0:NCH-1];
logic                tb_req_valid [0:NCH-1];
logic [REQ_ID_W-1:0] tb_req_id    [0:NCH-1];
wire                 tb_lane      [0:NCH-1];
wire                 tb_ready     [0:NCH-1];
wire                 tb_accepted  [0:NCH-1];

logic [31:0]         eng_address_ps0    [0:NCH-1], eng_address_ps1    [0:NCH-1];
logic [1:0]          eng_request_ps0    [0:NCH-1], eng_request_ps1    [0:NCH-1];
logic [255:0]        eng_wdata_ps0      [0:NCH-1], eng_wdata_ps1      [0:NCH-1];
logic [REQ_ID_W-1:0] eng_req_id_ps0     [0:NCH-1], eng_req_id_ps1     [0:NCH-1];
logic                eng_req_valid_ps0  [0:NCH-1], eng_req_valid_ps1  [0:NCH-1];

genvar gc;
generate
    for (gc = 0; gc < NCH; gc++) begin : g_lane
        assign tb_lane[gc]     = tb_address[gc][2];          // policy 1: PS = a[2]
        assign tb_ready[gc]    = tb_lane[gc] ? req_ready_ps1[gc] : req_ready_ps0[gc];
        assign tb_accepted[gc] = tb_owns_port[gc] & tb_req_valid[gc] & tb_ready[gc];
    end
endgenerate

always_comb begin
    for (int i = 0; i < N_CHANNELS; i++) begin
        req_address_ps0[i]    = '0;   req_address_ps1[i]    = '0;
        req_request_ps0[i]    = '0;   req_request_ps1[i]    = '0;
        req_write_data_ps0[i] = '0;   req_write_data_ps1[i] = '0;
        req_id_ps0[i]         = '0;   req_id_ps1[i]         = '0;
        req_valid_ps0[i]      = 1'b0; req_valid_ps1[i]      = 1'b0;
    end
    for (int c = 0; c < NCH; c++) begin
        if (tb_owns_port[c]) begin
            req_address_ps0[c]    = tb_address[c];   req_address_ps1[c]    = tb_address[c];
            req_write_data_ps0[c] = tb_data[c];      req_write_data_ps1[c] = tb_data[c];
            req_request_ps0[c]    = tb_request[c];   req_request_ps1[c]    = tb_request[c];
            req_id_ps0[c]         = tb_req_id[c];    req_id_ps1[c]         = tb_req_id[c];
            req_valid_ps0[c]      = tb_req_valid[c] & ~tb_lane[c];
            req_valid_ps1[c]      = tb_req_valid[c] &  tb_lane[c];
        end else begin
            req_address_ps0[c]    = eng_address_ps0[c];    req_address_ps1[c]    = eng_address_ps1[c];
            req_write_data_ps0[c] = eng_wdata_ps0[c];      req_write_data_ps1[c] = eng_wdata_ps1[c];
            req_request_ps0[c]    = eng_request_ps0[c];    req_request_ps1[c]    = eng_request_ps1[c];
            req_id_ps0[c]         = eng_req_id_ps0[c];     req_id_ps1[c]         = eng_req_id_ps1[c];
            req_valid_ps0[c]      = eng_req_valid_ps0[c];  req_valid_ps1[c]      = eng_req_valid_ps1[c];
        end
    end
end

////////////////////////////////////////////////////////////////////////////////
// Two engines
////////////////////////////////////////////////////////////////////////////////
logic                           q_wr_en   [0:NCH-1];
logic [P_NMP_BLK_IDX_WIDTH-1:0] q_wr_idx  [0:NCH-1];
logic [255:0]                   q_wr_data [0:NCH-1];
logic                           eng_start [0:NCH-1];
logic [P_NMP_SEQ_WIDTH-1:0]     eng_seq_len [0:NCH-1];
wire                            eng_busy  [0:NCH-1];
wire                            eng_done  [0:NCH-1];
wire                            o_valid   [0:NCH-1];
wire [P_NMP_OUT_IDX_WIDTH-1:0]  o_idx     [0:NCH-1];
wire [31:0]                     o_data    [0:NCH-1];
wire [31:0]                     l_data    [0:NCH-1];
wire signed [31:0]              m_data    [0:NCH-1];
wire [31:0]                     cyc_pass_k [0:NCH-1], cyc_softmax [0:NCH-1];
wire [31:0]                     cyc_pass_v [0:NCH-1], cyc_total   [0:NCH-1];
wire [31:0]                     n_beats    [0:NCH-1], n_dropped   [0:NCH-1];
wire [31:0]                     stall_credit_cnt [0:NCH-1], wait_picked_cnt [0:NCH-1];
wire [31:0]                     starve_cnt [0:NCH-1];
wire                            arith_overflow [0:NCH-1];

generate
    for (gc = 0; gc < NCH; gc++) begin : g_engine
        nmp_head_engine u_engine (
            .clock_i              (clk_450[gc]),
            .reset_ni             (reset_hbm_controller[gc]),
            .q_wr_en_i            (q_wr_en[gc]),
            .q_wr_idx_i           (q_wr_idx[gc]),
            .q_wr_data_i          (q_wr_data[gc]),
            .q_scale_wr_en_i      (1'b0),                   // fp16 only
            .q_scale_wr_data_i    ('0),
            .start_i              (eng_start[gc]),
            .base_k_blk_i         (BASE_K_BLK),
            .base_v_blk_i         (BASE_V_BLK),
            .base_k_scale_blk_i   ('0),
            .base_v_scale_blk_i   ('0),
            .seq_len_i            (eng_seq_len[gc]),
            .busy_o               (eng_busy[gc]),
            .done_o               (eng_done[gc]),
            .o_valid_o            (o_valid[gc]),
            .o_idx_o              (o_idx[gc]),
            .o_o                  (o_data[gc]),
            .l_o                  (l_data[gc]),
            .m_o                  (m_data[gc]),
            .address_ps0_o        (eng_address_ps0[gc]),
            .request_ps0_o        (eng_request_ps0[gc]),
            .write_data_ps0_o     (eng_wdata_ps0[gc]),
            .request_id_ps0_o     (eng_req_id_ps0[gc]),
            .request_valid_ps0_o  (eng_req_valid_ps0[gc]),
            .request_ready_ps0_i  (req_ready_ps0[gc] & ~tb_owns_port[gc]),
            .address_ps1_o        (eng_address_ps1[gc]),
            .request_ps1_o        (eng_request_ps1[gc]),
            .write_data_ps1_o     (eng_wdata_ps1[gc]),
            .request_id_ps1_o     (eng_req_id_ps1[gc]),
            .request_valid_ps1_o  (eng_req_valid_ps1[gc]),
            .request_ready_ps1_i  (req_ready_ps1[gc] & ~tb_owns_port[gc]),
            .rd_data_valid_ps0_i  (rd_data_valid_ps0[gc] & ~tb_owns_port[gc]),
            .rd_data_req_id_ps0_i (rd_data_req_id_ps0[gc]),
            .rd_data_ps0_i        (rd_data_ps0[gc]),
            .rd_data_valid_ps1_i  (rd_data_valid_ps1[gc] & ~tb_owns_port[gc]),
            .rd_data_req_id_ps1_i (rd_data_req_id_ps1[gc]),
            .rd_data_ps1_i        (rd_data_ps1[gc]),
            .cyc_pass_k_o         (cyc_pass_k[gc]),
            .cyc_softmax_o        (cyc_softmax[gc]),
            .cyc_pass_v_o         (cyc_pass_v[gc]),
            .cyc_total_o          (cyc_total[gc]),
            .stall_credit_cnt_o   (stall_credit_cnt[gc]),
            .wait_picked_cnt_o    (wait_picked_cnt[gc]),
            .starve_cnt_o         (starve_cnt[gc]),
            .n_beats_o            (n_beats[gc]),
            .n_dropped_o          (n_dropped[gc]),
            .arith_overflow_o     (arith_overflow[gc])
        );
    end
endgenerate

////////////////////////////////////////////////////////////////////////////////
// Stimulus, generated for the FULL S
////////////////////////////////////////////////////////////////////////////////
logic [31:0]  seq_len_mem [0:0];
logic [255:0] q_mem       [0:P_NMP_BLK_PER_ROW-1];
logic [255:0] k_mem       [0:MAX_BLK-1];
logic [255:0] v_mem       [0:MAX_BLK-1];
logic [31:0]  score_mem   [0:MAX_S-1];
logic [31:0]  ref_mem     [0:P_NMP_D_HEAD-1];
logic [31:0]  otilde_mem  [0:P_NMP_D_HEAD-1];
logic [31:0]  lm_mem      [0:1];

int unsigned  S;              // full context
int unsigned  S_CH;           // tokens handled by each channel
int unsigned  NCH_ACT;        // channels actually used: 1 in solo, 2 otherwise
int unsigned  TOK_OFF [0:NCH-1];   // first token of the slice each channel owns
string        mode;

logic [31:0]  o_mem  [0:NCH-1][0:P_NMP_D_HEAD-1];
logic         o_seen [0:NCH-1][0:P_NMP_D_HEAD-1];
logic [31:0]  l_seen [0:NCH-1];
logic signed [31:0] m_seen [0:NCH-1];
int unsigned  n_o_recv [0:NCH-1];
int unsigned  n_score [0:NCH-1], n_score_mism [0:NCH-1];

initial begin
    if (!$value$plusargs("mode=%s", mode)) mode = "split";
    $readmemh("nmp_seq_len.hex", seq_len_mem);
    $readmemh("nmp_q.hex",       q_mem);
    $readmemh("nmp_k.hex",       k_mem);
    $readmemh("nmp_v.hex",       v_mem);
    $readmemh("nmp_scores.hex",  score_mem);
    $readmemh("nmp_ref.hex",     ref_mem);
    $readmemh("nmp_otilde.hex",  otilde_mem);
    $readmemh("nmp_lm.hex",      lm_mem);
    S = seq_len_mem[0];
    if (S < 2 || S > MAX_S)
        $fatal(1, "nmp_multi_channel_tb: bad seq_len %0d", S);
    if (mode == "solo") begin
        NCH_ACT = 1;
        S_CH    = S;
        for (int c = 0; c < NCH; c++) TOK_OFF[c] = 0;
    end
    else if (mode == "split") begin
        NCH_ACT = NCH;
        if (S % (2 * NCH) != 0)
            $fatal(1, "+mode=split needs S divisible by %0d, got %0d", 2*NCH, S);
        S_CH = S / NCH;
        for (int c = 0; c < NCH; c++) TOK_OFF[c] = c * S_CH;
    end
    else if (mode == "indep") begin
        NCH_ACT = NCH;
        S_CH    = S;
        for (int c = 0; c < NCH; c++) TOK_OFF[c] = 0;
    end
    else $fatal(1, "+mode= must be solo, indep or split, got '%s'", mode);
    $display("[TB] mode=%s  S=%0d  tokens per channel=%0d  channels used=%0d",
             mode, S, S_CH, NCH_ACT);
    for (int c = 0; c < NCH_ACT; c++)
        $display("[TB]   channel %0d: tokens %0d .. %0d", c, TOK_OFF[c],
                 TOK_OFF[c] + S_CH - 1);
end

// Block b of channel c holds token TOK_OFF[c] + b/P_NMP_BLK_PER_ROW, so every
// engine sees its slice starting at block 0 of its own region and runs with
// seq_len = S_CH. In indep mode TOK_OFF is 0 for both and the two channels get
// identical copies.
function automatic logic [255:0] f_pre_data(input int c, input int unsigned idx);
    int unsigned blk_in_region, t, j;
    if (idx < S_CH * P_NMP_BLK_PER_ROW) begin
        blk_in_region = idx;
        t = TOK_OFF[c] + blk_in_region / P_NMP_BLK_PER_ROW;
        j = blk_in_region % P_NMP_BLK_PER_ROW;
        return k_mem[t * P_NMP_BLK_PER_ROW + j];
    end else begin
        blk_in_region = idx - S_CH * P_NMP_BLK_PER_ROW;
        t = TOK_OFF[c] + blk_in_region / P_NMP_BLK_PER_ROW;
        j = blk_in_region % P_NMP_BLK_PER_ROW;
        return v_mem[t * P_NMP_BLK_PER_ROW + j];
    end
endfunction

function automatic logic [P_NMP_BLK_ADDR_WIDTH-1:0] f_pre_blk(input int unsigned idx);
    if (idx < S_CH * P_NMP_BLK_PER_ROW)
        return BASE_K_BLK + idx[P_NMP_BLK_ADDR_WIDTH-1:0];
    else
        return BASE_V_BLK + (idx - S_CH * P_NMP_BLK_PER_ROW);
endfunction

////////////////////////////////////////////////////////////////////////////////
// Preload driver, one per channel, running concurrently
////////////////////////////////////////////////////////////////////////////////
logic        preload_go   [0:NCH-1];
logic        preload_done [0:NCH-1];
int unsigned pre_idx      [0:NCH-1];
int unsigned n_wr         [0:NCH-1];

generate
    for (gc = 0; gc < NCH; gc++) begin : g_preload
        always @(posedge clk_450[gc]) begin
            if (preload_go[gc] && !preload_done[gc]) begin
                if (tb_accepted[gc]) begin
                    n_wr[gc]++;
                    tb_req_id[gc] <= tb_req_id[gc] + 1'b1;
                end
                if (~tb_req_valid[gc] || tb_accepted[gc]) begin
                    if (pre_idx[gc] < 2 * S_CH * P_NMP_BLK_PER_ROW) begin
                        tb_address[gc]   <= f_nmp_blk_to_addr(f_pre_blk(pre_idx[gc]));
                        tb_data[gc]      <= f_pre_data(gc, pre_idx[gc]);
                        tb_request[gc]   <= P_WRT_REQ;
                        tb_req_valid[gc] <= 1'b1;
                        pre_idx[gc]++;
                    end else begin
                        tb_req_valid[gc]  <= 1'b0;
                        preload_done[gc]  <= 1'b1;
                    end
                end
            end
        end
    end
endgenerate

////////////////////////////////////////////////////////////////////////////////
// Collect (o~, l, m) and the scores of each channel
////////////////////////////////////////////////////////////////////////////////
generate
    for (gc = 0; gc < NCH; gc++) begin : g_collect
        always @(posedge clk_450[gc]) begin
            if (o_valid[gc]) begin
                o_mem [gc][o_idx[gc]] <= o_data[gc];
                o_seen[gc][o_idx[gc]] <= 1'b1;
                l_seen[gc] <= l_data[gc];
                m_seen[gc] <= m_data[gc];
                n_o_recv[gc]++;
            end
        end
    end
endgenerate

// Scores: engine on channel c produces the score of local token t, which is
// global token TOK_OFF[c] + t. In indep mode both channels cover all of them.
wire [P_NMP_SEQ_WIDTH-1:0] dp_tok [0:NCH-1];
wire [31:0]                dp_score [0:NCH-1];
wire                       dp_valid [0:NCH-1];
generate
    for (gc = 0; gc < NCH; gc++) begin : g_score
        assign dp_tok[gc]   = g_engine[gc].u_engine.dp_score_tok;
        assign dp_score[gc] = g_engine[gc].u_engine.dp_score;
        assign dp_valid[gc] = g_engine[gc].u_engine.dp_score_valid;
        always @(posedge clk_450[gc]) begin
            if (dp_valid[gc]) begin
                n_score[gc]++;
                if (dp_score[gc] !== score_mem[TOK_OFF[gc] + dp_tok[gc]]) begin
                    n_score_mism[gc]++;
                    if (n_score_mism[gc] <= 4)
                        $display("[TB SCORE] ch%0d local tok=%0d (global %0d) got %08x expected %08x at %0t",
                                 gc, dp_tok[gc], TOK_OFF[gc] + dp_tok[gc], dp_score[gc],
                                 score_mem[TOK_OFF[gc] + dp_tok[gc]], $time);
                end
            end
        end
    end
endgenerate

////////////////////////////////////////////////////////////////////////////////
// fp32 helpers (testbench only: the engine has no floating point left)
////////////////////////////////////////////////////////////////////////////////
function automatic real tb_fp32_to_real(input logic [31:0] f);
    logic sg; logic [7:0] e; logic [22:0] mn; logic [10:0] e64; real r;
    sg = f[31]; e = f[30:23]; mn = f[22:0];
    if (e == 8'd0)        r = 0.0;
    else if (e == 8'd255) r = 3.4028235e38;
    else begin
        e64 = 11'd1023 - 11'd127 + {3'd0, e};
        r   = $bitstoreal({1'b0, e64, mn, 29'd0});
    end
    return sg ? -r : r;
endfunction

function automatic real tb_pow2(input real x);
    return $pow(2.0, x);
endfunction

////////////////////////////////////////////////////////////////////////////////
// Run
////////////////////////////////////////////////////////////////////////////////
wire all_preload_done = (NCH_ACT == 1) ? preload_done[0]
                                       : (preload_done[0] & preload_done[1]);
wire all_engines_done = (NCH_ACT == 1) ? eng_done[0]
                                       : (eng_done[0] & eng_done[1]);

int unsigned run_cycles = 0;
logic        running = 1'b0, timed_out = 1'b0;
always @(posedge clk_450[0]) begin
    if (running) begin
        run_cycles++;
        if (run_cycles >= RUN_TIMEOUT) timed_out <= 1'b1;
    end
end

initial begin
    for (int c = 0; c < NCH; c++) begin
        tb_owns_port[c] = 1'b1;
        tb_address[c] = '0; tb_data[c] = '0; tb_request[c] = '0;
        tb_req_valid[c] = 1'b0; tb_req_id[c] = '0;
        preload_go[c] = 1'b0; preload_done[c] = 1'b0;
        pre_idx[c] = 0; n_wr[c] = 0; n_o_recv[c] = 0;
        n_score[c] = 0; n_score_mism[c] = 0;
        q_wr_en[c] = 1'b0; q_wr_idx[c] = '0; q_wr_data[c] = '0;
        eng_start[c] = 1'b0; eng_seq_len[c] = '0;
        for (int i = 0; i < P_NMP_D_HEAD; i++) begin
            o_mem[c][i] = '0; o_seen[c][i] = 1'b0;
        end
    end

    wait (reset_hbm_controller[0] === 1'b1);
    repeat (20) @(posedge clk_450[0]);
    $display("[TB] both channel controllers out of reset at %0t", $time);

    // ---- preload, both channels at the same time -------------------------
    $display("[TB] preload: %0d blocks per channel at %0t",
             2*S_CH*P_NMP_BLK_PER_ROW, $time);
    for (int c = 0; c < NCH_ACT; c++) preload_go[c] = 1'b1;
    wait (all_preload_done === 1'b1);
    for (int c = 0; c < NCH_ACT; c++)
        $display("[TB] preload done: ch%0d %0d writes at %0t", c, n_wr[c], $time);
    repeat (SETTLE_CYCLES) @(posedge clk_450[0]);

    // ---- hand the ports over, load q on both, start together -------------
    for (int c = 0; c < NCH_ACT; c++) tb_owns_port[c] <= 1'b0;
    @(posedge clk_450[0]);
    for (int j = 0; j < P_NMP_BLK_PER_ROW; j++) begin
        for (int c = 0; c < NCH_ACT; c++) begin
            q_wr_en[c]   <= 1'b1;
            q_wr_idx[c]  <= j[P_NMP_BLK_IDX_WIDTH-1:0];
            q_wr_data[c] <= q_mem[j];
        end
        @(posedge clk_450[0]);
    end
    for (int c = 0; c < NCH_ACT; c++) q_wr_en[c] <= 1'b0;
    @(posedge clk_450[0]);
    for (int c = 0; c < NCH_ACT; c++) eng_seq_len[c] <= S_CH[P_NMP_SEQ_WIDTH-1:0];
    // Both engines are released on the SAME edge: any interference between the
    // two channels has to show up as a difference from the single-channel run.
    for (int c = 0; c < NCH_ACT; c++) eng_start[c] <= 1'b1;
    @(posedge clk_450[0]);
    for (int c = 0; c < NCH_ACT; c++) eng_start[c] <= 1'b0;
    running = 1'b1;
    $display("[TB] %0d engine(s) started on the same edge at %0t", NCH_ACT, $time);

    wait (all_engines_done === 1'b1 || timed_out);
    @(posedge clk_450[0]);
    running = 1'b0;
    if (timed_out) $display("[TB] TIMEOUT after %0d cycles", run_cycles);
    repeat (20) @(posedge clk_450[0]);
    tb_summary(timed_out);
    $finish;
end

////////////////////////////////////////////////////////////////////////////////
// Checks
////////////////////////////////////////////////////////////////////////////////
task automatic tb_summary(input logic to);
    // loops run over NCH_ACT: in solo mode channel 1 never ran
    real l_r [0:NCH-1], m_r [0:NCH-1], w [0:NCH-1];
    real M, l_tot, o_r, exp_r, err, rel, max_rel;
    int  n_err, n_missing;
    real bw_cyc, bytes_ch;
    logic ok;

    $display("");
    for (int c = 0; c < NCH_ACT; c++) begin
        bytes_ch = 2.0 * real'(S_CH) * real'(P_NMP_BLK_PER_ROW) * real'(P_DATA_WIDTH/8);
        bw_cyc   = (cyc_total[c] > 0) ? bytes_ch / real'(cyc_total[c]) : 0.0;
        $display("[TB STAT] ch%0d: pass K %0d, softmax %0d, pass V %0d, total %0d",
                 c, cyc_pass_k[c], cyc_softmax[c], cyc_pass_v[c], cyc_total[c]);
        $display("[TB STAT] ch%0d: %0d beats, %0d dropped, %.2f B/cycle of %0d peak -> %.1f %% of channel peak",
                 c, n_beats[c], n_dropped[c], bw_cyc, 2*(P_DATA_WIDTH/8),
                 100.0*bw_cyc/(2.0*real'(P_DATA_WIDTH/8)));
    end
    // The number that says whether the channels interfere: if they do not, the
    // two totals are equal and each equals the single-channel run at S_CH.
    if (NCH_ACT > 1) $display("[TB STAT] PAIR: ch0 %0d vs ch1 %0d cycles, difference %0d (%.2f %%)",
             cyc_total[0], cyc_total[1],
             (cyc_total[0] > cyc_total[1]) ? cyc_total[0]-cyc_total[1] : cyc_total[1]-cyc_total[0],
             100.0 * real'((cyc_total[0] > cyc_total[1]) ? cyc_total[0]-cyc_total[1]
                                                        : cyc_total[1]-cyc_total[0])
                   / real'((cyc_total[0] > cyc_total[1]) ? cyc_total[0] : cyc_total[1]));
    if (NCH_ACT > 1) $display("[TB STAT] AGGREGATE: %.2f B/cycle over the two channels of %0d peak -> %.1f %%",
             (2.0*real'(NCH)*real'(S_CH)*real'(P_NMP_BLK_PER_ROW)*real'(P_DATA_WIDTH/8))
                 / real'((cyc_total[0] > cyc_total[1]) ? cyc_total[0] : cyc_total[1]),
             NCH*2*(P_DATA_WIDTH/8),
             100.0 * ((2.0*real'(NCH)*real'(S_CH)*real'(P_NMP_BLK_PER_ROW)*real'(P_DATA_WIDTH/8))
                 / real'((cyc_total[0] > cyc_total[1]) ? cyc_total[0] : cyc_total[1]))
                 / (real'(NCH)*2.0*real'(P_DATA_WIDTH/8)));

    n_missing = 0;
    for (int c = 0; c < NCH_ACT; c++)
        for (int i = 0; i < P_NMP_D_HEAD; i++)
            if (!o_seen[c][i]) n_missing++;

    for (int c = 0; c < NCH_ACT; c++) begin
        l_r[c] = tb_fp32_to_real(l_seen[c]);
        m_r[c] = real'(m_seen[c]) / 65536.0;      // Q15.16
        $display("[TB CHECK] ch%0d: l = %f, m = %f, %0d scores (%0d wrong), %0d of %0d outputs",
                 c, l_r[c], m_r[c], n_score[c], n_score_mism[c], n_o_recv[c], P_NMP_D_HEAD);
    end

    max_rel = 0.0; n_err = 0;
    if (mode == "solo") begin
        NCH_ACT = 1;
        S_CH    = S;
        for (int c = 0; c < NCH; c++) TOK_OFF[c] = 0;
    end
    else if (mode == "split") begin
        NCH_ACT = NCH;
        // FlashDecoding merge, exactly what a host would do with the two
        // partials. This is the check that striping one stream across channels
        // reproduces the single-channel head.
        M = (m_r[0] > m_r[1]) ? m_r[0] : m_r[1];
        for (int c = 0; c < NCH; c++) w[c] = tb_pow2(m_r[c] - M);
        l_tot = 0.0;
        for (int c = 0; c < NCH; c++) l_tot += l_r[c] * w[c];
        $display("[TB CHECK] merge: M = %f, weights %f / %f, l = %f (single-channel reference l = %f)",
                 M, w[0], w[1], l_tot, tb_fp32_to_real(lm_mem[0]));
        for (int i = 0; i < P_NMP_D_HEAD; i++) begin
            o_r = 0.0;
            for (int c = 0; c < NCH; c++)
                o_r += tb_fp32_to_real(o_mem[c][i]) * w[c];
            o_r   = o_r / l_tot;
            exp_r = tb_fp32_to_real(ref_mem[i]);
            err   = (o_r > exp_r) ? o_r - exp_r : exp_r - o_r;
            rel   = (exp_r != 0.0) ? err / ((exp_r < 0) ? -exp_r : exp_r) : err;
            if (rel > max_rel) max_rel = rel;
            if (err > ABS_TOL && rel > REL_TOL) begin
                n_err++;
                if (n_err <= 6)
                    $display("[TB CHECK] merged o[%0d] = %f, expected %f (rel %e)",
                             i, o_r, exp_r, rel);
            end
        end
        $display("[TB CHECK] merged head vs nmp_ref.hex: %0d errors, max rel err %e (tol %e)",
                 n_err, max_rel, REL_TOL);
    end
    else begin
        // Independent mode: each channel ran the whole head, so each must match
        // the single-channel reference bit for bit.
        for (int c = 0; c < NCH_ACT; c++) begin
            for (int i = 0; i < P_NMP_D_HEAD; i++)
                if (o_mem[c][i] !== otilde_mem[i]) begin
                    n_err++;
                    if (n_err <= 6)
                        $display("[TB CHECK] ch%0d o~[%0d] got %08x expected %08x",
                                 c, i, o_mem[c][i], otilde_mem[i]);
                end
            if (l_seen[c] !== lm_mem[0] || m_seen[c] !== lm_mem[1]) begin
                n_err++;
                $display("[TB CHECK] ch%0d l/m mismatch: %08x/%08x expected %08x/%08x",
                         c, l_seen[c], m_seen[c], lm_mem[0], lm_mem[1]);
            end
        end
        $display("[TB CHECK] both channels vs the single-channel reference: %0d errors",
                 n_err);
    end

    ok = !to && n_err == 0 && n_missing == 0;
    for (int c = 0; c < NCH_ACT; c++)
        ok = ok && (n_score_mism[c] == 0) && (n_dropped[c] == 0)
                && (arith_overflow[c] == 1'b0);
    $display("[TB SUMMARY] mode=%s  RESULT: %s", mode, ok ? "PASS" : "FAIL");
    $display("");
endtask

////////////////////////////////////////////////////////////////////////////////
// DUT
////////////////////////////////////////////////////////////////////////////////
HBM_controller_top #(.N_CHANNELS(N_CHANNELS))
u_hbm_core (
    .HBM_REF_CLK_0(HBM_REF_CLK_0),
    .ARESET_N_0(ARESET_N_0),
    .APB_PCLK_0(APB_PCLK),
    .APB_PRESET_N_0(APB_PRESET_N),
    .ARESET_N_1(ARESET_N_0),
    .APB_PCLK_1(APB_PCLK),
    .APB_PRESET_N_1(APB_PRESET_N),
    .dfi_clk_buf(clk_450),
    .req_address_ps0(req_address_ps0),
    .req_request_ps0(req_request_ps0),
    .req_write_data_ps0(req_write_data_ps0),
    .req_id_ps0(req_id_ps0),
    .req_valid_ps0(req_valid_ps0),
    .req_ready_ps0(req_ready_ps0),
    .req_address_ps1(req_address_ps1),
    .req_request_ps1(req_request_ps1),
    .req_write_data_ps1(req_write_data_ps1),
    .req_id_ps1(req_id_ps1),
    .req_valid_ps1(req_valid_ps1),
    .req_ready_ps1(req_ready_ps1),
    .rd_data_valid_ps0(rd_data_valid_ps0),
    .rd_data_req_id_ps0(rd_data_req_id_ps0),
    .rd_data_ps0(rd_data_ps0),
    .rd_data_valid_ps1(rd_data_valid_ps1),
    .rd_data_req_id_ps1(rd_data_req_id_ps1),
    .rd_data_ps1(rd_data_ps1),
    .reset_hbm_controller(reset_hbm_controller),
    .hbm_cattrip_output(hbm_cattrip_output)
);

endmodule
