`timescale 1ps/1ps

`include "hbm_controller.svh"

// ---------------------------------------------------------------------------
// Behavioural stand-in for HBM_controller_top, for fast functional checks of
// the NMP accelerator with Verilator (no Xilinx HBM PHY / simlib needed).
//
// NOT the controller: it only reproduces the request-port contract and the
// gross timing features the accelerator has to cope with:
//   * port v2 (2026-09-15): two lanes, one per pseudo-channel, each with a
//     same-cycle ready = reset released & address on this PS & target bank
//     queue empty. A request is taken on the edge where valid & ready; the
//     lane may change every cycle. Up to two requests per cycle per channel;
//   * NOT modelled: the CAS arbiter's read/write bundling rounds, and tFAW.
//     The real controller issues at most one CAS per cycle per PS in a fixed
//     bank rotation and serialises simultaneous activations; here a bank is
//     simply busy for a few cycles after accepting. Anything whose effect runs
//     through tFAW or through the arbiter's visit order CANNOT be evaluated
//     here - measure it in Questa against the real controller;
//   * mapping policy 1: PC = a[2], bank = a[6:3], column = a[14:10], row = a[28:15];
//   * open-row per bank: hit = short latency, miss = PRE+ACT+CAS latency;
//   * data returns per PS in CAS-issue order, i.e. OUT OF ORDER w.r.t. the
//     acceptance order when a hit overtakes a miss;
//   * a refresh window every tREFP cycles during which no CAS is issued;
//   * at most P_RD_ID_BUFFER_LEN reads in flight per PS (error if exceeded).
//
// 2026-09-16: every channel is now modelled, each with its own memory, banks,
// queues and counters, so a multi-channel testbench can run here. The channels
// share nothing but the clock and the reset - which is the same thing the RTL
// does, and is exactly the property nmp_multi_channel_tb is there to check.
//
// Do not add this file to the Vivado project: it redefines HBM_controller_top.
// ---------------------------------------------------------------------------

module hbm_channel_model #(
    parameter int CH_ID        = 0,
    parameter int P_DATA_WIDTH = 256
)(
    input                             clk,
    input                             reset_ni,

    input  [31:0]                     req_address_ps0,
    input  [1:0]                      req_request_ps0,
    input  [P_DATA_WIDTH-1:0]         req_write_data_ps0,
    input  [P_REQ_ID_WIDTH-1:0]       req_id_ps0,
    input                             req_valid_ps0,
    output logic                      req_ready_ps0,
    input  [31:0]                     req_address_ps1,
    input  [1:0]                      req_request_ps1,
    input  [P_DATA_WIDTH-1:0]         req_write_data_ps1,
    input  [P_REQ_ID_WIDTH-1:0]       req_id_ps1,
    input                             req_valid_ps1,
    output logic                      req_ready_ps1,

    output logic                      rd_data_valid_ps0,
    output logic [P_REQ_ID_WIDTH-1:0] rd_data_req_id_ps0,
    output logic [P_DATA_WIDTH-1:0]   rd_data_ps0,
    output logic                      rd_data_valid_ps1,
    output logic [P_REQ_ID_WIDTH-1:0] rd_data_req_id_ps1,
    output logic [P_DATA_WIDTH-1:0]   rd_data_ps1
);

    localparam int LAT_HIT        = 24;
    localparam int LAT_MISS       = 24 + 28;
    localparam int BANK_BUSY_HIT  = 2;
    localparam int BANK_BUSY_MISS = 30;
    localparam int REF_PERIOD     = 1220;
    localparam int REF_WINDOW     = 120;

    logic [P_DATA_WIDTH-1:0] mem [logic [31:0]];
    longint  cyc = 0;
    longint  bank_free [0:31];
    int      open_row  [0:31];
    int      inflight_ps0 = 0, inflight_ps1 = 0;
    int      max_inflight_ps0 = 0, max_inflight_ps1 = 0;
    int      n_ooo = 0;
    longint  last_ret_accept_ps0 = -1, last_ret_accept_ps1 = -1;
    int      n_acc = 0, n_miss = 0, n_acc_ps0 = 0, n_acc_ps1 = 0, n_both = 0;

    typedef struct { longint ready; longint acc_cyc;
                     logic [P_REQ_ID_WIDTH-1:0] id;
                     logic [P_DATA_WIDTH-1:0] data; } pend2_t;
    pend2_t q0 [$];
    pend2_t q1 [$];

    initial begin
        for (int b = 0; b < 32; b++) begin bank_free[b] = 0; open_row[b] = -1; end
        rd_data_valid_ps0  = 1'b0;  rd_data_valid_ps1  = 1'b0;
        rd_data_req_id_ps0 = '0;    rd_data_req_id_ps1 = '0;
        rd_data_ps0        = '0;    rd_data_ps1        = '0;
    end

    function automatic int f_bank(input logic [31:0] a);
        return int'({a[2], a[6:3]});
    endfunction
    function automatic int f_row(input logic [31:0] a);
        return int'(a[28:15]);
    endfunction
    function automatic bit f_in_refresh(input longint c);
        return ((c % REF_PERIOD) < REF_WINDOW);
    endfunction

    always_comb begin
        req_ready_ps0 = reset_ni && (req_address_ps0[2] == 1'b0)
                        && (bank_free[f_bank(req_address_ps0)] <= cyc);
        req_ready_ps1 = reset_ni && (req_address_ps1[2] == 1'b1)
                        && (bank_free[f_bank(req_address_ps1)] <= cyc);
    end

    task automatic accept_lane(input int ps, input logic [31:0] a, input logic [1:0] rq,
                               input logic [P_DATA_WIDTH-1:0] wd,
                               input logic [P_REQ_ID_WIDTH-1:0] id);
        int b, row;
        bit hit;
        longint lat, busy;
        pend2_t e;
        b    = f_bank(a);
        row  = f_row(a);
        hit  = (open_row[b] == row);
        busy = hit ? BANK_BUSY_HIT : BANK_BUSY_MISS;
        lat  = hit ? LAT_HIT : LAT_MISS;
        if (f_in_refresh(cyc)) begin
            busy += (REF_WINDOW - (cyc % REF_PERIOD));
            lat  += (REF_WINDOW - (cyc % REF_PERIOD));
        end
        bank_free[b] = cyc + busy;
        open_row[b]  = row;
        n_acc++;
        if (!hit) n_miss++;
        if (rq == P_WRT_REQ) begin
            mem[a] = wd;
        end else begin
            e.id      = id;
            e.acc_cyc = cyc;
            e.data    = mem.exists(a) ? mem[a] : {P_DATA_WIDTH{1'b1}};
            e.ready   = cyc + lat;
            if (ps == 0) begin
                q0.push_back(e);
                inflight_ps0++;
                if (inflight_ps0 > max_inflight_ps0) max_inflight_ps0 = inflight_ps0;
            end else begin
                q1.push_back(e);
                inflight_ps1++;
                if (inflight_ps1 > max_inflight_ps1) max_inflight_ps1 = inflight_ps1;
            end
            if (inflight_ps0 > P_RD_ID_BUFFER_LEN || inflight_ps1 > P_RD_ID_BUFFER_LEN)
                $display("[ MODEL ch%0d ]: ERROR more than %0d reads in flight on a PS at cycle %0d",
                         CH_ID, P_RD_ID_BUFFER_LEN, cyc);
        end
    endtask

    task automatic ret_ps(ref pend2_t q [$], input int ps);
        int best = -1;
        longint bestready = 0;
        for (int i = 0; i < q.size(); i++) begin
            if (q[i].ready <= cyc && (best < 0 || q[i].ready < bestready)) begin
                best = i; bestready = q[i].ready;
            end
        end
        if (ps == 0) rd_data_valid_ps0 <= 1'b0; else rd_data_valid_ps1 <= 1'b0;
        if (best >= 0) begin
            if (ps == 0) begin
                rd_data_valid_ps0  <= 1'b1;
                rd_data_req_id_ps0 <= q[best].id;
                rd_data_ps0        <= q[best].data;
                inflight_ps0--;
                if (q[best].acc_cyc < last_ret_accept_ps0) n_ooo++;
                if (q[best].acc_cyc > last_ret_accept_ps0) last_ret_accept_ps0 = q[best].acc_cyc;
            end else begin
                rd_data_valid_ps1  <= 1'b1;
                rd_data_req_id_ps1 <= q[best].id;
                rd_data_ps1        <= q[best].data;
                inflight_ps1--;
                if (q[best].acc_cyc < last_ret_accept_ps1) n_ooo++;
                if (q[best].acc_cyc > last_ret_accept_ps1) last_ret_accept_ps1 = q[best].acc_cyc;
            end
            q.delete(best);
        end
    endtask

    always @(posedge clk) begin
        bit a0, a1;
        a0 = reset_ni && req_valid_ps0 && req_ready_ps0;
        a1 = reset_ni && req_valid_ps1 && req_ready_ps1;
        cyc++;
        if (a0) begin accept_lane(0, req_address_ps0, req_request_ps0, req_write_data_ps0, req_id_ps0); n_acc_ps0++; end
        if (a1) begin accept_lane(1, req_address_ps1, req_request_ps1, req_write_data_ps1, req_id_ps1); n_acc_ps1++; end
        if (a0 && a1) n_both++;
        ret_ps(q0, 0);
        ret_ps(q1, 1);
    end

    final begin
        if (n_acc > 0)
            $display("[ MODEL ch%0d ]: %0d requests accepted (ps0 %0d, ps1 %0d, both same cycle %0d), %0d row misses, max in flight ps0=%0d ps1=%0d, %0d out-of-order returns",
                     CH_ID, n_acc, n_acc_ps0, n_acc_ps1, n_both, n_miss,
                     max_inflight_ps0, max_inflight_ps1, n_ooo);
    end

endmodule


module HBM_controller_top #(
    parameter N_CHANNELS   = 16,
    parameter P_DATA_WIDTH = 256
)(
    input  HBM_REF_CLK_0,
    input  ARESET_N_0,
    input  APB_PCLK_0,
    input  APB_PRESET_N_0,
    input  ARESET_N_1,
    input  APB_PCLK_1,
    input  APB_PRESET_N_1,

    output logic                      dfi_clk_buf [0:N_CHANNELS-1],
    output logic                      hbm_cattrip_output,

    input  [31:0]                     req_address_ps0      [0:N_CHANNELS-1],
    input  [1:0]                      req_request_ps0      [0:N_CHANNELS-1],
    input  [P_DATA_WIDTH-1:0]         req_write_data_ps0   [0:N_CHANNELS-1],
    input  [P_REQ_ID_WIDTH-1:0]       req_id_ps0           [0:N_CHANNELS-1],
    input                             req_valid_ps0        [0:N_CHANNELS-1],
    output logic                      req_ready_ps0        [0:N_CHANNELS-1],
    input  [31:0]                     req_address_ps1      [0:N_CHANNELS-1],
    input  [1:0]                      req_request_ps1      [0:N_CHANNELS-1],
    input  [P_DATA_WIDTH-1:0]         req_write_data_ps1   [0:N_CHANNELS-1],
    input  [P_REQ_ID_WIDTH-1:0]       req_id_ps1           [0:N_CHANNELS-1],
    input                             req_valid_ps1        [0:N_CHANNELS-1],
    output logic                      req_ready_ps1        [0:N_CHANNELS-1],
    output logic                      reset_hbm_controller [0:N_CHANNELS-1],

    output logic                      rd_data_valid_ps0    [0:N_CHANNELS-1],
    output logic                      rd_data_valid_ps1    [0:N_CHANNELS-1],
    output logic [P_REQ_ID_WIDTH-1:0] rd_data_req_id_ps0   [0:N_CHANNELS-1],
    output logic [P_DATA_WIDTH-1:0]   rd_data_ps0          [0:N_CHANNELS-1],
    output logic [P_REQ_ID_WIDTH-1:0] rd_data_req_id_ps1   [0:N_CHANNELS-1],
    output logic [P_DATA_WIDTH-1:0]   rd_data_ps1          [0:N_CHANNELS-1]
);

    localparam int CLK_HALF_PS  = 1111;     // 450 MHz channel clock
    localparam int RESET_CYCLES = 300;

    assign hbm_cattrip_output = 1'b0;

    logic clk;
    initial clk = 1'b0;
    always #(CLK_HALF_PS) clk = ~clk;

    logic rst_n = 1'b0;
    int   rst_cnt = 0;
    always @(posedge clk) begin
        if (!ARESET_N_0) begin
            rst_cnt = 0;
            rst_n   = 1'b0;
        end else if (rst_cnt < RESET_CYCLES) begin
            rst_cnt++;
            if (rst_cnt == RESET_CYCLES) rst_n = 1'b1;
        end
    end

    genvar g;
    generate
        for (g = 0; g < N_CHANNELS; g++) begin : g_ch
            assign dfi_clk_buf[g]          = clk;
            assign reset_hbm_controller[g] = rst_n;

            hbm_channel_model #(.CH_ID(g), .P_DATA_WIDTH(P_DATA_WIDTH)) u_ch (
                .clk                (clk),
                .reset_ni           (rst_n),
                .req_address_ps0    (req_address_ps0[g]),
                .req_request_ps0    (req_request_ps0[g]),
                .req_write_data_ps0 (req_write_data_ps0[g]),
                .req_id_ps0         (req_id_ps0[g]),
                .req_valid_ps0      (req_valid_ps0[g]),
                .req_ready_ps0      (req_ready_ps0[g]),
                .req_address_ps1    (req_address_ps1[g]),
                .req_request_ps1    (req_request_ps1[g]),
                .req_write_data_ps1 (req_write_data_ps1[g]),
                .req_id_ps1         (req_id_ps1[g]),
                .req_valid_ps1      (req_valid_ps1[g]),
                .req_ready_ps1      (req_ready_ps1[g]),
                .rd_data_valid_ps0  (rd_data_valid_ps0[g]),
                .rd_data_req_id_ps0 (rd_data_req_id_ps0[g]),
                .rd_data_ps0        (rd_data_ps0[g]),
                .rd_data_valid_ps1  (rd_data_valid_ps1[g]),
                .rd_data_req_id_ps1 (rd_data_req_id_ps1[g]),
                .rd_data_ps1        (rd_data_ps1[g])
            );
        end
    endgenerate

endmodule
