`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/*************************************************************************************/
/* NMP HEAD ENGINE (v1)                                                              */
/*                                                                                   */
/* One attention head of one decode step, on one DFI channel:                        */
/*                                                                                   */
/*   IDLE -> PASS_K -> SOFTMAX_EXP -> PASS_V -> OUTPUT -> DONE                       */
/*                                                                                   */
/*   PASS_K      : stream K_h (8 blocks per token from base_k_blk); every            */
/*                 beat is consumed when it arrives, in any order; the token         */
/*                 table sums the 8 partials of a token, the result is scaled        */
/*                 by C = log2(e)/sqrt(d) into s' (Q15.16); the running              */
/*                 maximum m' is kept while the scores go into the buffer            */
/*   SOFTMAX_EXP : scan the buffer, s'_t <- p_t = 2^(s'_t - m') in Q1.31,            */
/*                 l = sum_t p_t as a plain integer (nmp_exp2, 3 cycles)             */
/*   PASS_V      : stream V_h (from base_v_blk), o += p_t * v_t, any order           */
/*   OUTPUT      : o~[i] = sum_t p_t * v_t[i] streamed out as it is, plus            */
/*                 the two scalars l and m. NOT normalised: see the ports.           */
/*                                                                                   */
/* Each pseudo-channel has its own lane array: the two beats that may return         */
/* in the same cycle are processed in the same cycle. PS0 returns the even           */
/* blocks of a token and PS1 the odd ones.                                           */
/*                                                                                   */
/* q_h is written beforehand through the q_wr_* port (8 beats of 16 fp16).           */
/* The engine owns the request port of its channel: reads only in v1, the            */
/* KV cache is written by the host / testbench.                                      */
/*************************************************************************************/

module nmp_head_engine (
    input  logic                              clock_i,
    input  logic                              reset_ni,

    /* q_h load: 8 x 256 bit, chunk j holds q[16j .. 16j+15] */
    input  logic                              q_wr_en_i,
    input  logic [P_NMP_BLK_IDX_WIDTH-1:0]    q_wr_idx_i,
    input  logic [P_DATA_WIDTH-1:0]           q_wr_data_i,

    /* Job */
    input  logic                              start_i,
    input  logic [P_NMP_BLK_ADDR_WIDTH-1:0]   base_k_blk_i,     /* first block of K_h (even)             */
    input  logic [P_NMP_BLK_ADDR_WIDTH-1:0]   base_v_blk_i,     /* first block of V_h (even)             */
    input  logic [P_NMP_SEQ_WIDTH-1:0]        seq_len_i,        /* S = tokens in the context (1 .. 2048) */
    output logic                              busy_o,
    output logic                              done_o,           /* one cycle pulse after the last o_tilde */

    /* Head output, NOT normalised: the partial softmax state (o_tilde, l, m).
       o_tilde_i = sum_t p_t * v_t[i], fp32, one element per cycle;
       l = sum_t p_t, fp32; m = max_t s'_t, Q15.16.
       The consumer gets the head with o_i = o_tilde_i / l, and two of these
       triples merge into one (FlashDecoding split of the context):
           m   = max(m1, m2)
           l   = l1 * 2^(m1-m) + l2 * 2^(m2-m)
           o~  = o~1 * 2^(m1-m) + o~2 * 2^(m2-m)
       l_o and m_o are stable from the first o_valid_o until the next start_i. */
    output logic                              o_valid_o,
    output logic [P_NMP_OUT_IDX_WIDTH-1:0]    o_idx_o,
    output logic [P_NMP_F32_WIDTH-1:0]        o_o,              /* o_tilde_i                             */
    output logic [P_NMP_F32_WIDTH-1:0]        l_o,              /* sum of the p_t                        */
    output logic signed [31:0]                m_o,              /* the maximum m', Q15.16                */


    /* HBM_channel_controller request port, v2 (2026-09-15): two lanes, one
       per pseudo-channel, same-cycle ready. Lane p carries the blocks of
       parity p. See nmp_address_generator.sv.                              */
    output logic [31:0]                       address_ps0_o,
    output logic [P_REQ_WIDTH-1:0]            request_ps0_o,
    output logic [P_DATA_WIDTH-1:0]           write_data_ps0_o,
    output logic [P_REQ_ID_WIDTH-1:0]         request_id_ps0_o,
    output logic                              request_valid_ps0_o,
    input  logic                              request_ready_ps0_i,

    output logic [31:0]                       address_ps1_o,
    output logic [P_REQ_WIDTH-1:0]            request_ps1_o,
    output logic [P_DATA_WIDTH-1:0]           write_data_ps1_o,
    output logic [P_REQ_ID_WIDTH-1:0]         request_id_ps1_o,
    output logic                              request_valid_ps1_o,
    input  logic                              request_ready_ps1_i,

    /* HBM_channel_controller read data */
    input  logic                              rd_data_valid_ps0_i,
    input  logic [P_REQ_ID_WIDTH-1:0]         rd_data_req_id_ps0_i,
    input  logic [P_DATA_WIDTH-1:0]           rd_data_ps0_i,
    input  logic                              rd_data_valid_ps1_i,
    input  logic [P_REQ_ID_WIDTH-1:0]         rd_data_req_id_ps1_i,
    input  logic [P_DATA_WIDTH-1:0]           rd_data_ps1_i,

    /* Statistics (channel cycles) */
    output logic [31:0]                       cyc_pass_k_o,
    output logic [31:0]                       cyc_softmax_o,
    output logic [31:0]                       cyc_pass_v_o,
    output logic [31:0]                       cyc_total_o,
    output logic [31:0]                       stall_credit_cnt_o,
    output logic [31:0]                       wait_picked_cnt_o,
    output logic [31:0]                       starve_cnt_o,     /* pass cycles with no beat arriving      */
    output logic [31:0]                       n_beats_o,
    output logic [31:0]                       n_dropped_o,      /* returns outside the pass window        */
    output logic                              arith_overflow_o  /* sticky: an aligned product did not fit */
);

/* States */
localparam [2:0] S_IDLE        = 3'd0;
localparam [2:0] S_PASS_K      = 3'd1;
localparam [2:0] S_SOFTMAX_EXP = 3'd2;
localparam [2:0] S_PASS_V      = 3'd3;
localparam [2:0] S_OUTPUT      = 3'd4;
localparam [2:0] S_DONE        = 3'd5;

/* Was a real 1/sqrt(d) = 0.08838834764831845 in v1 step 1: now the model
   scale and the change of base are folded into one exact fixed point constant */
localparam logic signed [32:0] LP_SCALE = { 1'b0, P_NMP_SCALE_Q32 };     /* log2(e)/sqrt(d), Q0.32 plus the sign bit; follows P_NMP_D_HEAD */
localparam [3:0] LP_DRAIN      = 4'd9;                                   /* register stage + 5 lane stages + accumulators (2026-09-18: +1, reduction tree in two stages) */

/* SEGMENTS (2026-09-17). The engine places a returning beat by the distance
   between its request id and a base id, in the P_REQ_ID_WIDTH-bit id space.
   Until today the base was the id that opened the PASS, so a whole pass had to
   fit in half the id space: 2 * S * (d/16) <= 2^P_REQ_ID_WIDTH, i.e. S <= 2048
   at d = 128. That bound was never a property of the controller: an id only
   has to be unique among the beats in flight, at most P_NMP_INFLIGHT_MAX = 128
   of them. So a pass is now walked in SEGMENTS of at most LP_SEG_BLK blocks,
   each one a separate job of the address generator, and the base id is taken
   again at every segment boundary. Nothing else is reset across segments: the
   token table, the output accumulators and the running max all keep going,
   and a boundary costs one drain (outstanding == 0) of a few tens of cycles.
   With LP_SEG_BLK = 2^(P_REQ_ID_WIDTH-1) every job that fitted before is still
   one segment, so the earlier measurements are reproduced cycle for cycle.
   The bound on S is now the channel capacity: 2 * S * (d/16) <= 2^24 blocks.
   Below, LP_SEG_BLK is checked to be a multiple of the blocks per token, so no
   token ever straddles a boundary.                                          */
localparam int LP_SEG_BLK = 1 << ( P_REQ_ID_WIDTH - 1 );

// synthesis translate_off
initial begin
    if ( ( LP_SEG_BLK % P_NMP_BLK_PER_ROW ) != 0 ) begin
        $fatal(1, "nmp_head_engine: LP_SEG_BLK = %0d is not a multiple of %0d blocks per token",
               LP_SEG_BLK, P_NMP_BLK_PER_ROW);
    end
    if ( ( 2 * P_NMP_MAX_SEQ_LEN * P_NMP_BLK_PER_ROW ) > ( 1 << P_NMP_BLK_ADDR_WIDTH ) ) begin
        $fatal(1, "nmp_head_engine: K and V for S_max = %0d do not fit in the channel (%0d blocks)",
               P_NMP_MAX_SEQ_LEN, 1 << P_NMP_BLK_ADDR_WIDTH);
    end
    /* A head dimension with no row in the P_NMP_SCALE_Q32 table leaves the
       constant at zero, which scales every score to zero and produces a
       uniform softmax instead of an error. Catch it at elaboration.        */
    if ( P_NMP_SCALE_Q32 == 32'h0000_0000 ) begin
        $fatal(1, "nmp_head_engine: no P_NMP_SCALE_Q32 row for d = %0d - add it in nmp_accelerator.svh",
               P_NMP_D_HEAD);
    end
end
// synthesis translate_on

logic [2:0]                        r_state;

/* Job registers */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   r_base_k_blk;
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   r_base_v_blk;
logic [P_NMP_SEQ_WIDTH-1:0]        r_seq_len;
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   n_blk_pass;                  /* 8 * S */

assign n_blk_pass = { { (P_NMP_BLK_ADDR_WIDTH-P_NMP_SEQ_WIDTH-P_NMP_BLK_IDX_WIDTH) { 1'b0 } }, r_seq_len, { P_NMP_BLK_IDX_WIDTH { 1'b0 } } };

logic in_pass;
logic in_pass_v;
assign in_pass   = ( r_state == S_PASS_K ) || ( r_state == S_PASS_V );
assign in_pass_v = ( r_state == S_PASS_V );

/* q_h store */
logic [P_DATA_WIDTH-1:0]           r_q [0:P_NMP_BLK_PER_ROW-1];

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        for ( integer i = 0; i < P_NMP_BLK_PER_ROW; i = i + 1 ) begin
            r_q[i] <= { P_DATA_WIDTH { 1'b0 } };
        end
    end
    else begin
        if ( q_wr_en_i ) begin
            r_q[q_wr_idx_i] <= q_wr_data_i;
        end
    end
end

/*******************************/
/* ADDRESS GENERATOR           */
/*******************************/
logic                              ag_start;
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   ag_base_blk;
logic                              ag_busy;
logic                              ag_done;
logic [P_NMP_INFLIGHT_WIDTH:0]     ag_outstanding;
logic [P_REQ_ID_WIDTH-1:0]         ag_next_req_id;
logic [1:0]                        credit_return;
logic                              acc0;                        /* beat on PS0 accepted this cycle  */
logic                              acc1;                        /* beat on PS1 accepted this cycle  */

/*******************************/
/* SEGMENTS OF A PASS          */
/*******************************/
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   n_blk_in;                    /* 8 * seq_len_i, needed in S_IDLE   */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   r_seg_base_off;              /* first block of the open segment   */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   r_seg_n;                     /* blocks in the open segment        */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   seg_end;                     /* r_seg_base_off + r_seg_n          */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   seg_rem;                     /* blocks of the pass after seg_end  */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   next_seg_n;
logic                              seg_more;                    /* the pass goes on after this one   */
logic                              seg_done;                    /* issued and returned, all of it    */
logic                              r_pass_start;                /* one cycle: a PASS (not a segment) begins */

assign n_blk_in   = { { (P_NMP_BLK_ADDR_WIDTH-P_NMP_SEQ_WIDTH-P_NMP_BLK_IDX_WIDTH) { 1'b0 } }, seq_len_i, { P_NMP_BLK_IDX_WIDTH { 1'b0 } } };
assign seg_end    = r_seg_base_off + r_seg_n;
assign seg_rem    = n_blk_pass - seg_end;
assign seg_more   = ( seg_end < n_blk_pass );
assign next_seg_n = ( seg_rem > P_NMP_BLK_ADDR_WIDTH'(LP_SEG_BLK) ) ? P_NMP_BLK_ADDR_WIDTH'(LP_SEG_BLK) : seg_rem;
/* ~ag_start covers the one cycle between raising start and busy going high */
assign seg_done   = ~ag_busy & ~ag_start & ( ag_outstanding == '0 );

nmp_address_generator u_address_generator (
    .clock_i             (clock_i),
    .reset_ni            (reset_ni),
    .start_i             (ag_start),
    .base_blk_i          (ag_base_blk),
    .n_blk_i             (r_seg_n),                               /* one SEGMENT, not the pass */
    .busy_o              (ag_busy),
    .done_o              (ag_done),
    .credit_ps0_i        (acc0),                                  /* a beat of PS0 consumed this cycle */
    .credit_ps1_i        (acc1),
    .outstanding_o       (ag_outstanding),
    .next_req_id_o       (ag_next_req_id),
    .address_ps0_o       (address_ps0_o),
    .request_ps0_o       (request_ps0_o),
    .request_id_ps0_o    (request_id_ps0_o),
    .request_valid_ps0_o (request_valid_ps0_o),
    .request_ready_ps0_i (request_ready_ps0_i),
    .address_ps1_o       (address_ps1_o),
    .request_ps1_o       (request_ps1_o),
    .request_id_ps1_o    (request_id_ps1_o),
    .request_valid_ps1_o (request_valid_ps1_o),
    .request_ready_ps1_i (request_ready_ps1_i),
    .stall_credit_cnt_o  (stall_credit_cnt_o),
    .wait_picked_cnt_o   (wait_picked_cnt_o)
);

assign write_data_ps0_o = { P_DATA_WIDTH { 1'b0 } };             /* v1: no writes */
assign write_data_ps1_o = { P_DATA_WIDTH { 1'b0 } };

/*******************************/
/* BEAT DECODE (per PS)        */
/*******************************/
/* A returned beat belongs to the open SEGMENT if its offset (id - base id) is
   inside [0, r_seg_n) and on the PS its parity says. Anything else is dropped.
   Its position in the pass is r_seg_base_off + offset.                      */
logic [P_REQ_ID_WIDTH-1:0]         r_base_req_id;
logic                              r_pass_open;                 /* accept returns                   */
logic [P_REQ_ID_WIDTH-1:0]         off0;                        /* beat offset PS0                  */
logic [P_REQ_ID_WIDTH-1:0]         off1;                        /* beat pffset PS1                  */
/* acc0 / acc1 are declared above the address generator: it needs them as credits */

logic [P_NMP_SEQ_WIDTH-1:0]        tok0;                        /* What token on PS0 */
logic [P_NMP_SEQ_WIDTH-1:0]        tok1;                        /* What token on PS1 */
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk0;                        /* What block on PS0 */
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk1;                        /* What block on PS1 */
logic                              drop0;
logic                              drop1;

assign off0  = rd_data_req_id_ps0_i - r_base_req_id;
assign off1  = rd_data_req_id_ps1_i - r_base_req_id;

/* The offset lives in the P_REQ_ID_WIDTH space and wraps there on purpose: a
   beat left over from the previous segment or pass comes back with an id
   below the base, the subtraction wraps, and the offset lands far past the
   window. That is why a segment is at most half the id space. (A segment is
   also drained before the next one starts, so such a beat cannot in fact
   exist; the wrap is a second line of defence.)
   r_seg_n is P_NMP_BLK_ADDR_WIDTH wide, so zero extend the offset before
   comparing.                                                                */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   off0_ext;
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   off1_ext;
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   off0_abs;                    /* position in the PASS             */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   off1_abs;

assign off0_ext = { { (P_NMP_BLK_ADDR_WIDTH-P_REQ_ID_WIDTH) { 1'b0 } }, off0 };
assign off1_ext = { { (P_NMP_BLK_ADDR_WIDTH-P_REQ_ID_WIDTH) { 1'b0 } }, off1 };
/* r_seg_base_off is a multiple of LP_SEG_BLK and the offset is below it, so
   this add has no carry: the tool reduces it to wires.                      */
assign off0_abs = r_seg_base_off + off0_ext;
assign off1_abs = r_seg_base_off + off1_ext;

/* Check if the beat can be accepted */
assign acc0  = rd_data_valid_ps0_i & r_pass_open & ( off0_ext < r_seg_n ) & ( off0[0] == 1'b0 );
assign acc1  = rd_data_valid_ps1_i & r_pass_open & ( off1_ext < r_seg_n ) & ( off1[0] == 1'b1 );

/* Beat dropped */
assign drop0 = rd_data_valid_ps0_i & ~acc0;
assign drop1 = rd_data_valid_ps1_i & ~acc1;

/* Actual token, counted from the start of the PASS */
assign tok0  = off0_abs[P_NMP_BLK_IDX_WIDTH +: P_NMP_SEQ_WIDTH];
assign tok1  = off1_abs[P_NMP_BLK_IDX_WIDTH +: P_NMP_SEQ_WIDTH];

/* Actual block */
assign blk0  = off0_abs[P_NMP_BLK_IDX_WIDTH-1:0];
assign blk1  = off1_abs[P_NMP_BLK_IDX_WIDTH-1:0];

/* Credit to the address generator */
assign credit_return = { 1'b0, acc0 } + { 1'b0, acc1 };

/*******************************/
/* SCORE BUFFER (S x 32 bit)   */
/*******************************/
/* Holds s'_t in Q15.16 during PASS_K, then the softmax scan overwrites each
   entry in place with p_t in Q1.31. Same 32-bit word, two different formats:
   nothing in the buffer is fp32 any more.
   Two read ports: port 0 serves the softmax scan and PS0, port 1 serves PS1 */
logic [P_NMP_SCORE_ADDR_WIDTH-1:0] sb_read_addr_0;
logic [P_NMP_SCORE_ADDR_WIDTH-1:0] sb_read_addr_1;
logic [P_NMP_SCORE_ADDR_WIDTH-1:0] sb_write_addr;
logic [P_NMP_F32_WIDTH-1:0]        sb_data_in;
logic                              sb_wr_en;
logic [P_NMP_F32_WIDTH-1:0]        sb_data_out_0;
logic [P_NMP_F32_WIDTH-1:0]        sb_data_out_1;

dual_port_ram #(
    .DATA_WIDTH(P_NMP_F32_WIDTH),
    .ADDR_WIDTH(P_NMP_SCORE_ADDR_WIDTH)
)
score_buffer (
    .data_in(sb_data_in),
    .read_addr_0(sb_read_addr_0),
    .read_addr_1(sb_read_addr_1),
    .write_addr(sb_write_addr),
    .wr_en(sb_wr_en),
    .clk(clock_i),
    .data_out_0(sb_data_out_0),
    .data_out_1(sb_data_out_1)
);

/*******************************/
/* REGISTER STAGE (per PS)     */
/*******************************/
/* One register between the channel and the lane arrays, so that p_t, read
   from the score buffer with one cycle of latency, travels with its beat */
logic                              r_b0_valid;
logic [P_DATA_WIDTH-1:0]           r_b0_data;
logic [P_NMP_SEQ_WIDTH-1:0]        r_b0_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    r_b0_blk;
logic [P_DATA_WIDTH-1:0]           r_b0_q;
logic                              r_b1_valid;
logic [P_DATA_WIDTH-1:0]           r_b1_data;
logic [P_NMP_SEQ_WIDTH-1:0]        r_b1_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    r_b1_blk;
logic [P_DATA_WIDTH-1:0]           r_b1_q;
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   r_beats_accepted;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_b0_valid       <= 1'b0;
        r_b0_data        <= { P_DATA_WIDTH { 1'b0 } };
        r_b0_tok         <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r_b0_blk         <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r_b0_q           <= { P_DATA_WIDTH { 1'b0 } };
        r_b1_valid       <= 1'b0;
        r_b1_data        <= { P_DATA_WIDTH { 1'b0 } };
        r_b1_tok         <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r_b1_blk         <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r_b1_q           <= { P_DATA_WIDTH { 1'b0 } };
        r_beats_accepted <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
    end
    else begin
        r_b0_valid <= acc0;
        r_b0_data  <= rd_data_ps0_i;
        r_b0_tok   <= tok0;
        r_b0_blk   <= blk0;
        r_b0_q     <= r_q[blk0];
        r_b1_valid <= acc1;
        r_b1_data  <= rd_data_ps1_i;
        r_b1_tok   <= tok1;
        r_b1_blk   <= blk1;
        r_b1_q     <= r_q[blk1];
        if ( r_pass_start ) begin                                /* a PASS, not a segment */
            r_beats_accepted <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
        end
        else begin
            r_beats_accepted <= r_beats_accepted + { { (P_NMP_BLK_ADDR_WIDTH-2) { 1'b0 } }, credit_return };
        end
    end
end

/*******************************/
/* LANE ARRAYS (one per PS)    */
/*******************************/
logic                              la0_valid;
logic [P_NMP_SEQ_WIDTH-1:0]        la0_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    la0_blk;
logic                              la0_mode_v;
logic signed [P_NMP_ACC_W-1:0]     la0_partial;
logic [P_NMP_ELEM_PER_BEAT*P_NMP_ACC_W-1:0] la0_prod;
logic                              la0_overflow;
logic                              la1_valid;
logic [P_NMP_SEQ_WIDTH-1:0]        la1_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    la1_blk;
logic                              la1_mode_v;
logic signed [P_NMP_ACC_W-1:0]     la1_partial;
logic [P_NMP_ELEM_PER_BEAT*P_NMP_ACC_W-1:0] la1_prod;
logic                              la1_overflow;

nmp_lane_array u_lanes_ps0 (
    .clock_i      (clock_i),
    .reset_ni     (reset_ni),
    .beat_valid_i (r_b0_valid),
    .beat_data_i  (r_b0_data),
    .beat_tok_i   (r_b0_tok),
    .beat_blk_i   (r_b0_blk),
    .mode_v_i     (in_pass_v),
    .q_chunk_i    (r_b0_q),
    .p_fixed_i    (sb_data_out_0),                              /* p[tok0] of the beat now in r_b0_*, already Q1.31 */
    .out_valid_o  (la0_valid),
    .out_tok_o    (la0_tok),
    .out_blk_o    (la0_blk),
    .out_mode_v_o (la0_mode_v),
    .partial_o    (la0_partial),
    .prod_o       (la0_prod),
    .overflow_o   (la0_overflow)
);

nmp_lane_array u_lanes_ps1 (
    .clock_i      (clock_i),
    .reset_ni     (reset_ni),
    .beat_valid_i (r_b1_valid),
    .beat_data_i  (r_b1_data),
    .beat_tok_i   (r_b1_tok),
    .beat_blk_i   (r_b1_blk),
    .mode_v_i     (in_pass_v),
    .q_chunk_i    (r_b1_q),
    .p_fixed_i    (sb_data_out_1),
    .out_valid_o  (la1_valid),
    .out_tok_o    (la1_tok),
    .out_blk_o    (la1_blk),
    .out_mode_v_o (la1_mode_v),
    .partial_o    (la1_partial),
    .prod_o       (la1_prod),
    .overflow_o   (la1_overflow)
);

/*******************************/
/* TOKEN TABLE (K pass)        */
/*******************************/
logic                              tt_clear;
logic                              tt_score_valid;
logic [P_NMP_SEQ_WIDTH-1:0]        tt_score_tok;
logic signed [P_NMP_ACC_W-1:0]     tt_score_acc;
logic                              tt_queue_overflow;

nmp_token_table u_token_table (
    .clock_i          (clock_i),
    .reset_ni         (reset_ni),
    .clear_i          (tt_clear),
    .in0_valid_i      (la0_valid & ~la0_mode_v),
    .in0_tok_i        (la0_tok),
    .in0_blk_i        (la0_blk),
    .in0_partial_i    (la0_partial),
    .in1_valid_i      (la1_valid & ~la1_mode_v),
    .in1_tok_i        (la1_tok),
    .in1_blk_i        (la1_blk),
    .in1_partial_i    (la1_partial),
    .score_valid_o    (tt_score_valid),
    .score_tok_o      (tt_score_tok),
    .score_acc_o      (tt_score_acc),
    .queue_overflow_o (tt_queue_overflow)
);

/*******************************/
/* OUTPUT ACCUMULATORS (V pass)*/
/*******************************/
logic                              oa_clear;
logic [P_NMP_OUT_IDX_WIDTH-1:0]    oa_rd_idx;
logic signed [P_NMP_ACC_W-1:0]     oa_rd_acc;

nmp_output_acc u_output_acc (
    .clock_i     (clock_i),
    .reset_ni    (reset_ni),
    .clear_i     (oa_clear),
    .in0_valid_i (la0_valid & la0_mode_v),
    .in0_blk_i   (la0_blk),
    .in0_prod_i  (la0_prod),
    .in1_valid_i (la1_valid & la1_mode_v),
    .in1_blk_i   (la1_blk),
    .in1_prod_i  (la1_prod),
    .rd_idx_i    (oa_rd_idx),
    .rd_acc_o    (oa_rd_acc)
);


/******************************************************************************/
/* SCORE SCALING (K pass): accumulator -> s', fixed point                     */
/*                                                                            */
/* The token table hands out the exact integer dot product of one token,      */
/* acc = q . k_t, on the accumulator grid (Q31.32: value = acc / 2^32).       */
/* The softmax needs                                                          */
/*                                                                            */
/*     p_t = e^(s_t - m)          with  s_t = (q . k_t) / sqrt(d)             */
/*                                                                            */
/* which we compute in base 2, because 2^x costs a shift plus a small table   */
/* while e^x does not exist in hardware:                                      */
/*                                                                            */
/*     p_t = 2^(s'_t - m')        with  s'_t = acc_t * C,  C = log2(e)/sqrt(d)*/
/*                                                                            */
/* One constant absorbs both the model scale (1/sqrt(d)) and the change of    */
/* base (log2 e), because they multiply the same number. Applying it here,    */
/* at the output of the token table, costs ONE multiplier for the whole       */
/* engine: at most one score leaves the table per cycle.                      */
/*                                                                            */
/* Formats (Qm.n = m integer bits, n fractional bits, value = X / 2^n):       */
/*     tt_score_acc  Q31.32  signed, 64 bit   (the accumulator grid)          */
/*     LP_SCALE      Q0.32   unsigned value, carried in a 33-bit signed word  */
/*     product       Q32.64  signed, 97 bit   (fractional bits add up)        */
/*     score_scaled  Q15.16  signed, 32 bit   (+-32768, step 2^-16)           */
/*                                                                            */
/* Hence the right shift of 32 + 32 - 16 = 48 bits. The 97-bit intermediate   */
/* is mandatory: the product of a 36-bit accumulator by a 30-bit constant     */
/* already needs 65 bits, and SystemVerilog would size the multiply from the  */
/* assignment context, silently wrapping it.                                  */
/*                                                                            */
/* Every operand is signed so that >>> propagates the sign on its own. The    */
/* shift truncates toward -infinity (floor), which is what the Python         */
/* reference does too, so the two stay bit exact.                             */
/*                                                                            */
/* s' saturates for |q . k_t| > ~2.6e5, far above anything an LLM produces    */
/* but reachable with synthetic stress vectors: the sticky flag reports it.   */
/******************************************************************************/

/* C = log2(e) / sqrt(128) in Q0.32, sign extended to 33 bits (MSB = 0)       */
localparam int                 LP_SCALE_FRAC  = 32;                                              /* fractional bits of C          */
localparam int                 LP_SCORE_FRAC  = 16;                                              /* fractional bits of s'         */
localparam int                 LP_SCORE_W     = 32;                                              /* total width of s'             */
localparam int                 LP_PROD_W      = P_NMP_ACC_W + 33;                                /* 97: no wrap possible          */
localparam int                 LP_SCORE_SHIFT = P_NMP_ACC_FRAC + LP_SCALE_FRAC - LP_SCORE_FRAC;  /* 32 + 32 - 16 = 48            */

/* 2026-09-13: this was one always_comb - multiply, align, saturation check and
   clamp - feeding a single register. All of it in one cycle means a 64x33
   multiply in one cycle, and a DSP48 only does 27x18: Vivado chains three of
   them with nothing in between, so the three delays add up. 3.386 ns of pure
   logic, 79 % of the worst path, the critical path of the whole engine once
   the output accumulator was fixed.
   Now it is three stages. A DSP can only use its own internal registers if the
   RTL has a register in the matching place, and stage 1 exists exactly to give
   the multiplier one.
   This costs latency, not throughput: the stages are a conveyor, one score
   still leaves per cycle, and in practice a score is produced once every 8
   beats so the pipe is mostly empty. r_scores_written counts on
   dp_score_valid, which is still the LAST stage, so the exit condition of
   S_PASS_K is unchanged - when all S scores have been counted they have all
   left the pipe already.                                                     */

/* stage 1: the exact product and nothing else */
logic signed [LP_PROD_W-1:0]   s1_prod;                                                          /* Q32.64, exact                 */
logic                          s1_valid;
logic [P_NMP_SEQ_WIDTH-1:0]    s1_tok;

/* stage 2: aligned to 16 fractional bits, and the saturation verdict. Only the
   33 bits the clamp actually reads are kept, not the whole 97-bit word.      */
logic signed [LP_SCORE_W-1:0]  s2_low;                                                           /* Q15.16 if it fits             */
logic                          s2_neg;                                                           /* sign of the aligned value     */
logic                          s2_sat;                                                           /* s' did not fit in 32 bits     */
logic                          s2_valid;
logic [P_NMP_SEQ_WIDTH-1:0]    s2_tok;

logic signed [LP_PROD_W-1:0]   score_shifted;                                                    /* Q_.16, value in the low bits  */
logic                          score_sat;
logic signed [LP_SCORE_W-1:0]  score_scaled;                                                     /* Q15.16, goes to the buffer    */

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        s1_prod  <= { LP_PROD_W { 1'b0 } };
        s1_valid <= 1'b0;
        s1_tok   <= { P_NMP_SEQ_WIDTH { 1'b0 } };
    end
    else begin
        /* Exact product: 64-bit signed accumulator by the 33-bit signed constant */
        s1_prod  <= tt_score_acc * LP_SCALE;
        s1_valid <= tt_score_valid;
        s1_tok   <= tt_score_tok;
    end
end

/* Back to 16 fractional bits. Arithmetic shift: the sign extends itself.
   The value fits in a 32-bit signed word only when every bit above the sign
   position is a copy of it: all ones, or all zeros.                          */
assign score_shifted = s1_prod >>> LP_SCORE_SHIFT;
assign score_sat     = ~( ( &score_shifted[LP_PROD_W-1:LP_SCORE_W-1] ) | ( ~|score_shifted[LP_PROD_W-1:LP_SCORE_W-1] ) );

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        s2_low   <= { LP_SCORE_W { 1'b0 } };
        s2_neg   <= 1'b0;
        s2_sat   <= 1'b0;
        s2_valid <= 1'b0;
        s2_tok   <= { P_NMP_SEQ_WIDTH { 1'b0 } };
    end
    else begin
        s2_low   <= score_shifted[LP_SCORE_W-1:0];
        s2_neg   <= score_shifted[LP_PROD_W-1];
        s2_sat   <= score_sat;
        s2_valid <= s1_valid;
        s2_tok   <= s1_tok;
    end
end

/* Clamp instead of wrapping: a wrapped score would silently reorder the
   softmax, a clamped one only flattens the tail and raises the flag          */
assign score_scaled = s2_sat ? ( s2_neg ? 32'sh8000_0000 : 32'sh7FFF_FFFF )
                             : s2_low;

/**************************************************************************/
/* SCORE: stage 3, into the buffer, running maximum m'                    */
/**************************************************************************/
logic                              dp_score_valid;
logic signed [P_NMP_SEQ_WIDTH-1:0] dp_score_tok;
logic signed [LP_SCORE_W-1:0]      dp_score;                    /* s'_t, Q15.16                      */
logic signed [LP_SCORE_W-1:0]      r_max;                       /* m', Q15.16                        */
logic                              r_max_init;
logic [P_NMP_SEQ_WIDTH-1:0]        r_scores_written;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        dp_score_valid <= 1'b0;
        dp_score_tok   <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        dp_score       <= { LP_SCORE_W { 1'b0 } };
    end
    else begin
        dp_score_valid <= s2_valid;
        dp_score_tok   <= s2_tok;
        dp_score       <= score_scaled;
    end
end

/******************************************************************************/
/* SOFTMAX SCAN                                                               */
/*                                                                            */
/* One address per cycle: the read is issued at cycle c, the word is on       */
/* sb_data_out_0 at c+1 (flagged by r_scan_valid_d, with its index in         */
/* r_scan_idx_d), and nmp_exp2 gives p_t back at c+4 together with the index  */
/* it came in with. The write back therefore lags the read by four cycles and */
/* never touches an address the scan has still to read: no delay line is      */
/* needed here, the tag is the delay line.                                    */
/*                                                                            */
/* l is a plain integer sum of the p_t in Q1.31. S <= 2048 values below 2^32  */
/* cannot exceed 2^43, so LP_L_W bits are enough and nothing is ever rounded. */
/******************************************************************************/
localparam int LP_L_W = P_NMP_P_FIXED_W + P_NMP_SEQ_WIDTH;       /* 44: exact, no growth possible    */

logic [P_NMP_SEQ_WIDTH-1:0]        r_scan_idx;                  /* next address to read              */
logic                              r_scan_valid_d;              /* data for r_scan_idx_d is on sb_data_out_0 */
logic [P_NMP_SEQ_WIDTH-1:0]        r_scan_idx_d;
logic                              r_scan_active;
logic [LP_L_W-1:0]                 r_l;                         /* softmax denominator, Q13.31       */
logic [P_NMP_SEQ_WIDTH-1:0]        r_p_written;                 /* p_t written back so far           */

/* nmp_exp2: p_t = 2^(s'_t - m'), three cycles, one result per cycle */
logic                              ex_valid;
logic [P_NMP_SEQ_WIDTH-1:0]        ex_tag;
logic [P_NMP_P_FIXED_W-1:0]        ex_p;

assign r_scan_active = ( r_state == S_SOFTMAX_EXP );

nmp_exp2 #(
    .P_SCORE_W    (LP_SCORE_W),
    .P_SCORE_FRAC (LP_SCORE_FRAC)
) u_exp2 (
    .clock_i  (clock_i),
    .reset_ni (reset_ni),
    .valid_i  (r_scan_valid_d),
    .s_i      (sb_data_out_0),                                  /* s'_t straight out of the buffer   */
    .m_i      (r_max),                                          /* m', frozen since the end of K     */
    .tag_i    (r_scan_idx_d),
    .valid_o  (ex_valid),
    .tag_o    (ex_tag),
    .p_o      (ex_p)
);

/* Score buffer ports */
always_comb begin
    if ( r_scan_active ) begin
        sb_read_addr_0 = r_scan_idx[P_NMP_SCORE_ADDR_WIDTH-1:0];
    end
    else begin
        sb_read_addr_0 = tok0[P_NMP_SCORE_ADDR_WIDTH-1:0];      /* V pass: p_t of the PS0 beat */
    end
    sb_read_addr_1 = tok1[P_NMP_SCORE_ADDR_WIDTH-1:0];          /* V pass: p_t of the PS1 beat */

    if ( r_state == S_SOFTMAX_EXP ) begin
        sb_wr_en      = ex_valid;                               /* four cycles behind the read       */
        sb_write_addr = ex_tag[P_NMP_SCORE_ADDR_WIDTH-1:0];
        sb_data_in    = ex_p;
    end
    else begin
        sb_wr_en      = dp_score_valid;
        sb_write_addr = dp_score_tok[P_NMP_SCORE_ADDR_WIDTH-1:0];
        sb_data_in    = dp_score;
    end
end

/*******************************/
/* OUTPUT STREAM               */
/*******************************/
/* 128 accumulators converted to fp32 and streamed out as they are: no
   division, so no divider and no `real` anywhere in the datapath.        */
/* 2026-09-13: nmp_output_acc now registers rd_acc_o, so a read takes a cycle.
   The loop is therefore split in two halves that run in the same cycle:
     - the issue side puts r_out_idx on oa_rd_idx and bumps it;
     - the return side takes the word asked for in the PREVIOUS cycle, which is
       what r_out_rd_v / r_out_rd_idx carry, converts it and drives o_o.
   The index that comes out with o_valid_o is r_out_rd_idx, NOT r_out_idx: the
   latter has already moved on. The whole stream costs one cycle more than
   before (130 instead of 129 per head).                                    */
logic                              r_out_busy;
logic [P_NMP_OUT_IDX_WIDTH:0]      r_out_idx;
logic                              r_out_done;
logic                              r_out_rd_v;                  /* a read is coming back this cycle  */
logic [P_NMP_OUT_IDX_WIDTH-1:0]    r_out_rd_idx;                /* which element it is               */
/* 2026-09-18: the Q31.32 -> fp32 conversion was the critical path (20 logic
   levels). It is now cut in two registered halves: r_oc_* holds the first
   half (sign, magnitude, leading one), o_o gets the second. o_valid_o comes
   one cycle later than before; done_o already waits for the last read to
   return and is not affected. l_o goes through the same two halves.        */
logic                              r_oc_v;
logic [P_NMP_OUT_IDX_WIDTH-1:0]    r_oc_idx;
t_nmp_fp32_half                    r_oc_h;
logic                              r_lc_v;
t_nmp_fp32_half                    r_lc_h;

assign oa_rd_idx = r_out_idx[P_NMP_OUT_IDX_WIDTH-1:0];

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_out_busy   <= 1'b0;
        r_out_idx    <= { P_NMP_OUT_IDX_WIDTH+1 { 1'b0 } };
        r_out_done   <= 1'b0;
        r_out_rd_v   <= 1'b0;
        r_out_rd_idx <= { P_NMP_OUT_IDX_WIDTH { 1'b0 } };
        r_oc_v      <= 1'b0;
        r_oc_idx    <= { P_NMP_OUT_IDX_WIDTH { 1'b0 } };
        r_oc_h      <= '0;
        r_lc_v      <= 1'b0;
        r_lc_h      <= '0;
        o_valid_o   <= 1'b0;
        o_idx_o     <= { P_NMP_OUT_IDX_WIDTH { 1'b0 } };
        o_o         <= { P_NMP_F32_WIDTH { 1'b0 } };
        l_o         <= { P_NMP_F32_WIDTH { 1'b0 } };
        m_o         <= { 32 { 1'b0 } };
    end
    else begin
        r_out_done <= 1'b0;
        r_oc_v     <= 1'b0;
        r_lc_v     <= 1'b0;
        /* second half of the conversion, one cycle after the first */
        o_valid_o <= r_oc_v;
        if ( r_oc_v ) begin
            o_idx_o <= r_oc_idx;
            o_o     <= f_nmp_acc_to_fp32_h2( r_oc_h );          /* o_tilde, not normalised */
        end
        if ( r_lc_v ) begin
            l_o     <= f_nmp_acc_to_fp32_h2( r_lc_h );
        end
        if ( r_state == S_OUTPUT && ~r_out_busy && ~r_out_done ) begin
            r_out_busy <= 1'b1;
            r_out_idx  <= { P_NMP_OUT_IDX_WIDTH+1 { 1'b0 } };
            r_out_rd_v <= 1'b0;
            /* l and m are final by now and do not change for the rest of the
               job: latch them once here, two cycles before the first o_valid_o.
               r_l is Q13.31 while the conversion reads a Q31.32 word, so it
               is doubled on the way in - otherwise l would come out halved.    */
            r_lc_v     <= 1'b1;
            r_lc_h     <= f_nmp_acc_to_fp32_h1( { { (P_NMP_ACC_W-LP_L_W-1) { 1'b0 } }, r_l, 1'b0 } );
            m_o        <= r_max;
        end
        else if ( r_out_busy ) begin

            /* issue side: ask for the next element */
            if ( r_out_idx == P_NMP_D_HEAD ) begin
                r_out_rd_v <= 1'b0;
            end
            else begin
                r_out_rd_v   <= 1'b1;
                r_out_rd_idx <= r_out_idx[P_NMP_OUT_IDX_WIDTH-1:0];
                r_out_idx    <= r_out_idx + 1'b1;
            end

            /* return side: oa_rd_acc holds the element asked for last cycle;
               first half of the conversion here, second half above         */
            if ( r_out_rd_v ) begin
                r_oc_v   <= 1'b1;
                r_oc_idx <= r_out_rd_idx;
                r_oc_h   <= f_nmp_acc_to_fp32_h1( oa_rd_acc );
            end

            /* done only once the last element has actually come back */
            if ( r_out_idx == P_NMP_D_HEAD && ~r_out_rd_v ) begin
                r_out_busy <= 1'b0;
                r_out_done <= 1'b1;
            end
        end
    end
end

/*******************************/
/* MAIN SEQUENCER              */
/*******************************/
logic [3:0] r_drain;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_state          <= S_IDLE;
        r_base_k_blk     <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
        r_base_v_blk     <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
        r_seq_len        <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r_base_req_id    <= { P_REQ_ID_WIDTH { 1'b0 } };
        r_pass_open      <= 1'b0;
        ag_start         <= 1'b0;
        ag_base_blk      <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
        tt_clear         <= 1'b0;
        oa_clear         <= 1'b0;
        r_l              <= { LP_L_W { 1'b0 } };
        r_scan_idx       <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r_scan_valid_d   <= 1'b0;
        r_scan_idx_d     <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r_p_written      <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r_max            <= 32'sh8000_0000;
        r_max_init       <= 1'b0;
        r_scores_written <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r_drain          <= 4'd0;
        r_seg_base_off   <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
        r_seg_n          <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
        r_pass_start     <= 1'b0;
        busy_o           <= 1'b0;
        done_o           <= 1'b0;
    end
    else begin
        ag_start       <= 1'b0;
        r_pass_start   <= 1'b0;
        tt_clear       <= 1'b0;
        oa_clear       <= 1'b0;
        done_o         <= 1'b0;
        r_scan_valid_d <= 1'b0;

        case ( r_state )

            S_IDLE: begin
                if ( start_i ) begin
                    r_base_k_blk     <= base_k_blk_i;
                    r_base_v_blk     <= base_v_blk_i;
                    r_seq_len        <= seq_len_i;
                    ag_base_blk      <= base_k_blk_i;
                    ag_start         <= 1'b1;                    /* generator latches base/n on the next edge */
                    r_pass_start     <= 1'b1;
                    r_seg_base_off   <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
                    r_seg_n          <= ( n_blk_in > P_NMP_BLK_ADDR_WIDTH'(LP_SEG_BLK) ) ? P_NMP_BLK_ADDR_WIDTH'(LP_SEG_BLK) : n_blk_in;
                    r_base_req_id    <= ag_next_req_id;          /* id of the first request of the segment    */
                    r_pass_open      <= 1'b1;
                    tt_clear         <= 1'b1;
                    oa_clear         <= 1'b1;
                    r_scores_written <= { P_NMP_SEQ_WIDTH { 1'b0 } };
                    r_max_init       <= 1'b0;
                    busy_o           <= 1'b1;
                    r_state          <= S_PASS_K;
                end
            end

            S_PASS_K: begin
                /* next segment: only once this one is fully issued AND returned */
                if ( r_pass_open && seg_done && seg_more ) begin
                    r_seg_base_off <= seg_end;
                    r_seg_n        <= next_seg_n;
                    ag_base_blk    <= ag_base_blk + r_seg_n;
                    ag_start       <= 1'b1;
                    r_base_req_id  <= ag_next_req_id;
                end
                /* scores arrive one per cycle at most; keep the running maximum */
                if ( dp_score_valid ) begin
                    r_scores_written <= r_scores_written + 1'b1;
                    if ( ~r_max_init || (dp_score > r_max) ) begin
                        r_max <= dp_score;
                    end
                    r_max_init <= 1'b1;
                end
                if ( r_scores_written == r_seq_len && ~dp_score_valid ) begin
                    r_pass_open <= 1'b0;
                    r_scan_idx  <= { P_NMP_SEQ_WIDTH { 1'b0 } };
                    r_l         <= { LP_L_W { 1'b0 } };
                    r_p_written <= { P_NMP_SEQ_WIDTH { 1'b0 } };
                    r_state     <= S_SOFTMAX_EXP;
                end
            end

            S_SOFTMAX_EXP: begin
                /* read s'_i, write back p_i = 2^(s'_i - m'), l += p_i */
                if ( r_scan_idx < r_seq_len ) begin
                    r_scan_idx     <= r_scan_idx + 1'b1;
                    r_scan_valid_d <= 1'b1;
                    r_scan_idx_d   <= r_scan_idx;
                end
                /* the sum follows the exp2 output, not the read: exact integer */
                if ( ex_valid ) begin
                    r_l         <= r_l + { { (LP_L_W-P_NMP_P_FIXED_W) { 1'b0 } }, ex_p };
                    r_p_written <= r_p_written + 1'b1;
                end
                /* leave only when every p_t is back in the buffer: the three
                   stages of nmp_exp2 are still full when the last read goes out */
                if ( r_p_written == r_seq_len ) begin
                    ag_base_blk    <= r_base_v_blk;
                    ag_start       <= 1'b1;
                    r_pass_start   <= 1'b1;
                    r_seg_base_off <= { P_NMP_BLK_ADDR_WIDTH { 1'b0 } };
                    r_seg_n        <= ( n_blk_pass > P_NMP_BLK_ADDR_WIDTH'(LP_SEG_BLK) ) ? P_NMP_BLK_ADDR_WIDTH'(LP_SEG_BLK) : n_blk_pass;
                    r_base_req_id  <= ag_next_req_id;
                    r_pass_open    <= 1'b1;
                    r_drain        <= 4'd0;
                    r_state        <= S_PASS_V;
                end
            end

            S_PASS_V: begin
                if ( r_pass_open && seg_done && seg_more ) begin
                    r_seg_base_off <= seg_end;
                    r_seg_n        <= next_seg_n;
                    ag_base_blk    <= ag_base_blk + r_seg_n;
                    ag_start       <= 1'b1;
                    r_base_req_id  <= ag_next_req_id;
                end
                /* all beats accepted, then let the pipeline finish */
                if ( r_beats_accepted == n_blk_pass && ~ag_start ) begin
                    r_drain <= r_drain + 1'b1;
                    if ( r_drain == LP_DRAIN ) begin
                        r_pass_open <= 1'b0;
                        r_state     <= S_OUTPUT;
                    end
                end
                else begin
                    r_drain <= 4'd0;
                end
            end

            S_OUTPUT: begin
                if ( r_out_done ) begin
                    r_state <= S_DONE;
                end
            end

            S_DONE: begin
                done_o  <= 1'b1;
                busy_o  <= 1'b0;
                r_state <= S_IDLE;
            end

            default: begin
                r_state <= S_IDLE;
            end
        endcase
    end
end

/*******************************/
/* STATISTICS                  */
/*******************************/
/* NMP_NO_STATS (synthesis only, set by scripts/*_nmp_ooc.tcl): the nine 32-bit
   counters read by the testbench are tied to zero and their logic is not
   built. arith_overflow_o is a functional flag and is always built.
   Simulation never defines NMP_NO_STATS: the sim path below is unchanged. */
`ifndef NMP_NO_STATS
always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        cyc_pass_k_o     <= 32'd0;
        cyc_softmax_o    <= 32'd0;
        cyc_pass_v_o     <= 32'd0;
        cyc_total_o      <= 32'd0;
        starve_cnt_o     <= 32'd0;
        n_beats_o        <= 32'd0;
        n_dropped_o      <= 32'd0;
        arith_overflow_o <= 1'b0;
    end
    else begin
        if ( r_state == S_IDLE && start_i ) begin
            cyc_pass_k_o     <= 32'd0;
            cyc_softmax_o    <= 32'd0;
            cyc_pass_v_o     <= 32'd0;
            cyc_total_o      <= 32'd0;
            starve_cnt_o     <= 32'd0;
            n_beats_o        <= 32'd0;
            n_dropped_o      <= 32'd0;
            arith_overflow_o <= 1'b0;
        end
        else if ( r_state != S_IDLE ) begin
            cyc_total_o <= cyc_total_o + 1'b1;
            if ( r_state == S_PASS_K ) begin
                cyc_pass_k_o <= cyc_pass_k_o + 1'b1;
            end
            if ( r_scan_active ) begin
                cyc_softmax_o <= cyc_softmax_o + 1'b1;
            end
            if ( r_state == S_PASS_V ) begin
                cyc_pass_v_o <= cyc_pass_v_o + 1'b1;
            end
            if ( in_pass && ~acc0 && ~acc1 ) begin
                starve_cnt_o <= starve_cnt_o + 1'b1;
            end
            n_beats_o   <= n_beats_o   + { 30'd0, credit_return };
            n_dropped_o <= n_dropped_o + { 31'd0, drop0 } + { 31'd0, drop1 };
            if ( la0_overflow || la1_overflow || tt_queue_overflow ) begin
                arith_overflow_o <= 1'b1;
            end
        end
    end
end

`else
assign cyc_pass_k_o  = 32'd0;
assign cyc_softmax_o = 32'd0;
assign cyc_pass_v_o  = 32'd0;
assign cyc_total_o   = 32'd0;
assign starve_cnt_o  = 32'd0;
assign n_beats_o     = 32'd0;
assign n_dropped_o   = 32'd0;
always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        arith_overflow_o <= 1'b0;
    end
    else begin
        if ( r_state == S_IDLE && start_i ) begin
            arith_overflow_o <= 1'b0;
        end
        else if ( r_state != S_IDLE && ( la0_overflow || la1_overflow || tt_queue_overflow ) ) begin
            arith_overflow_o <= 1'b1;
        end
    end
end
`endif

`ifdef DEBUG
always @ ( posedge clock_i ) begin
    if ( reset_ni == 1'b1 ) begin
        if ( r_state == S_IDLE && start_i ) begin
            $display("[ NMP ENGINE ]: start S=%0d base_k=%0d base_v=%0d at %0t", seq_len_i, base_k_blk_i, base_v_blk_i, $time);
        end
        if ( drop0 ) begin
            $display("[ NMP ENGINE ]: DROPPED PS0 id %0d (offset %0d, window %0d, base %0d) at %0t", rd_data_req_id_ps0_i, off0, r_seg_n, r_base_req_id, $time);
        end
        if ( drop1 ) begin
            $display("[ NMP ENGINE ]: DROPPED PS1 id %0d (offset %0d, window %0d, base %0d) at %0t", rd_data_req_id_ps1_i, off1, r_seg_n, r_base_req_id, $time);
        end
        /* the verdict now lives in stage 2, so pair it with stage 2's token:
           tt_score_acc is two stages upstream and no longer the right one     */
        if ( s2_valid && s2_sat ) begin
            $display("[ NMP ENGINE ]: WARNING score of token %0d saturated (aligned 0x%08x, neg %0d) at %0t",
                     s2_tok, s2_low, s2_neg, $time);
        end
        if ( r_state == S_PASS_K && r_scores_written == r_seq_len && ~dp_score_valid ) begin
            $display("[ NMP ENGINE ]: pass K done after %0d cycles, max=%f (0x%08x, Q15.16) at %0t",
                     cyc_pass_k_o, real'(r_max) / real'(1 << LP_SCORE_FRAC), r_max, $time);
        end
        if ( r_state == S_SOFTMAX_EXP && r_p_written == r_seq_len ) begin
            $display("[ NMP ENGINE ]: softmax done, l=%f (0x%011x, Q13.31) at %0t",
                     real'(r_l) / real'(64'd1 << P_NMP_P_FIXED_FRAC), r_l, $time);
        end
        if ( r_state == S_PASS_V && r_beats_accepted == n_blk_pass && r_drain == LP_DRAIN ) begin
            $display("[ NMP ENGINE ]: pass V done after %0d cycles at %0t", cyc_pass_v_o, $time);
        end
        if ( r_state == S_DONE ) begin
            $display("[ NMP ENGINE ]: done, total %0d cycles (K %0d, softmax %0d, V %0d), %0d beats, %0d dropped, credit stalls %0d, extra picked waits %0d, starved %0d, overflow %0b at %0t",
                     cyc_total_o, cyc_pass_k_o, cyc_softmax_o, cyc_pass_v_o, n_beats_o, n_dropped_o, stall_credit_cnt_o, wait_picked_cnt_o, starve_cnt_o, arith_overflow_o, $time);
        end
    end
end
`endif

endmodule
