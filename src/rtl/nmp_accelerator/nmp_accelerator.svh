`ifndef NMP_ACCELERATOR_SVH__
`define NMP_ACCELERATOR_SVH__

`include "hbm_controller.svh"

/******************************************************************************/
/* NEAR-MEMORY PROCESSING (NMP) ACCELERATOR - v1                              */
/*                                                                            */
/* Single attention head (MHA, decode step) served by one DFI channel:        */
/*   pass K : s_t = q . k_t / sqrt(d)      (one score per token)              */
/*   softmax: p_t = exp(s_t - max) , l = sum(p_t)                             */
/*   pass V : o   = sum(p_t . v_t) / l                                        */
/*                                                                            */
/* Everything is expressed in beats of the HBM channel (P_DATA_WIDTH = 256 b  */
/* = 16 fp16 elements) and in channel clock cycles.                           */
/*                                                                            */
/* v1 arithmetic: fp16 x fp16 products are exact integers (11 x 11 bits) and  */
/* are accumulated, after alignment, in wide two's complement fixed-point     */
/* accumulators (P_NMP_ACC_W bits, P_NMP_ACC_FRAC fractional bits). Integer   */
/* sums are exact and order independent, so beats are consumed in the order  */
/* in which the channel returns them. Floating point appears only at the      */
/* boundaries (fp16 in, fp32 out) and, until step 2, in the softmax scan.     */
/******************************************************************************/

/* Element format. fp16 by default; with the define NMP_DTYPE_MXINT8 the
   elements of q, K and V are MXINT8 (OCP Microscaling v1.0): int8 elements,
   32 per beat, and one E8M0 scale per block of 32 elements, so a block is
   exactly one beat of one pseudo-channel.                                    */
`ifdef NMP_DTYPE_MXINT8
localparam       P_NMP_DTYPE_MXINT8      = 1;
`else
localparam       P_NMP_DTYPE_MXINT8      = 0;
`endif

/* MXINT8 block scale: E8M0 code c, X = 2^(c - 127). The int8 element P is
   read as P / 64, so an element is worth P * 2^(c - 127 - 6).               */
localparam       P_NMP_MX_SCALE_W        = 8;
localparam       P_NMP_MX_SCALE_BIAS     = 127;
localparam       P_NMP_MX_ELEM_FRAC      = 6;

/* MXINT8 pass V, where the block scale of v is applied. By default p_t is
   shifted once per beat, by the scale plus P_NMP_MX_PSH_GUARD guard bits, and
   each lane multiplies the shifted p_t by Pv and drops the guard bits
   (nmp_lane_array_mxint8_preshift). With the define NMP_MX_V_POSTSHIFT each
   lane shifts its own product p_t * Pv to the grid instead
   (nmp_lane_array_mxint8, 32 shifts per beat).                               */
`ifdef NMP_MX_V_POSTSHIFT
`define NMP_MX_LANE_ARRAY nmp_lane_array_mxint8
`else
`define NMP_MX_LANE_ARRAY nmp_lane_array_mxint8_preshift
`endif
localparam       P_NMP_MX_PSH_GUARD      = 8;                                      /* guard bits below the grid       */

/* MXINT8 scale layout in memory. A beat of a scale region carries the 32
   scales of a WINDOW: 32 consecutive blocks of the same pseudo-channel.
   Window w of PS p is the beat at (scale base + 2w + p), so it lives on PS p
   itself; its byte i is the scale of block 64w + 2i + p of the pass.
   The engine keeps P_NMP_MX_SLOTS windows per PS on chip and reads them in
   bursts of P_NMP_MX_SLOTS scale beats, before the data that needs them: a
   burst walks the scale region sequentially, and between two bursts the data
   stream runs on its own rows without interruption.                         */
localparam       P_NMP_MX_WIN            = 32;                                     /* blocks of one PS per scale beat */
localparam       P_NMP_MX_WIN_WIDTH      = $clog2(P_NMP_MX_WIN);                   /* 5                               */
localparam       P_NMP_MX_SLOTS          = 32;                                     /* windows on chip per PS, = burst */
localparam       P_NMP_MX_SLOT_WIDTH     = $clog2(P_NMP_MX_SLOTS);                 /* 5                               */

/* Element format and geometry of a head */
localparam       P_NMP_ELEM_WIDTH        = P_NMP_DTYPE_MXINT8 ? 8 : 16;            /* int8 or fp16                    */
localparam       P_NMP_ELEM_PER_BEAT     = P_DATA_WIDTH / P_NMP_ELEM_WIDTH;        /* 32 or 16 elements per 32 B block*/
localparam       P_NMP_D_HEAD            = 128;                                    /* head dimension (OPT-6.7B)       */
localparam       P_NMP_BLK_PER_ROW       = P_NMP_D_HEAD / P_NMP_ELEM_PER_BEAT;     /* blocks per k_t: 8 fp16, 4 MXINT8*/
localparam       P_NMP_BLK_IDX_WIDTH     = $clog2(P_NMP_BLK_PER_ROW);              /* 3 at fp16, 2 at MXINT8          */

/* C = log2(e)/sqrt(d) as Q0.32: the constant the score scaling multiplies by.
   It DEPENDS ON d, so it has to move whenever P_NMP_D_HEAD moves - that is the
   whole reason it lives here next to d and not as a literal in the engine.
   Precomputed, so nothing relies on elaboration-time real arithmetic.
   utils/nmp_gen_vectors.py computes the same value from d with the identical
   formula. Sweeping another d means adding its row here.
   Only powers of two are legal: the block offset is split as {token, block}
   with a P_NMP_BLK_IDX_WIDTH-wide block field, which needs a power-of-two
   number of blocks per token.                                              */
localparam logic [31:0] P_NMP_SCALE_Q32 =
      ( P_NMP_D_HEAD ==   64 ) ? 32'h2E2A8ECA :
      ( P_NMP_D_HEAD ==  128 ) ? 32'h20A4FB7B :
      ( P_NMP_D_HEAD ==  256 ) ? 32'h17154765 :
      ( P_NMP_D_HEAD ==  512 ) ? 32'h10527DBE :
      ( P_NMP_D_HEAD == 1024 ) ? 32'h0B8AA3B3 : 32'h0000_0000;

/* Context length supported by the score buffer (MAX_SEQ_LEN x 32 bit: 64 KB =
   16 RAMB36 at 16384). Since the segmented pass (nmp_head_engine, 2026-09-17)
   this is the ONLY thing that bounds S in the engine; the channel bounds it at
   2 * S * (d/16) <= 2^24 blocks. The request id width no longer does.       */
localparam       P_NMP_MAX_SEQ_LEN       = 32768;
localparam       P_NMP_SEQ_WIDTH         = $clog2(P_NMP_MAX_SEQ_LEN) + 1;          /* 12: holds 0 .. 2048             */
localparam       P_NMP_SCORE_ADDR_WIDTH  = $clog2(P_NMP_MAX_SEQ_LEN);              /* 11                              */

/* fp32 word (scores in the buffer, p_t, outputs) */
localparam       P_NMP_F32_WIDTH         = 32;

/* Fixed-point accumulator: two's complement, value = acc / 2^P_NMP_ACC_FRAC   */
localparam       P_NMP_ACC_W             = 64;
localparam       P_NMP_ACC_FRAC          = 32;

/* fp16 decode: 11-bit significand, exponent in [-14, 15] (6-bit signed)      */
localparam       P_NMP_SIG_W             = 11;
localparam       P_NMP_EXP_W             = 6;

/* p_t as unsigned fixed point Q1.31 in the V pass: value = p_fixed / 2^31    */
localparam       P_NMP_P_FIXED_W         = 32;
localparam       P_NMP_P_FIXED_FRAC      = 31;

/* Lane product: (up to 32-bit significand) x (11-bit significand)            */
localparam       P_NMP_PROD_W            = P_NMP_P_FIXED_W + P_NMP_SIG_W;          /* 43                              */

/* Stagger the row crossings across the banks. 0 = original mapping (DEFAULT,
   and the one every number in the paper was measured with), 1 = skewed.

   MEASURED 16/09/2026, Questa, real controller, S = 512, mode B:
       skew 0 -> 6754 cycles, 38,81 B/cycle, 60,6 % of channel peak
       skew 1 -> 7360 cycles, 35,62 B/cycle, 55,7 % of channel peak
   The skew is 9 % SLOWER, not faster, and at S = 2048 it also corrupted the
   scores. Keep it at 0. The reasoning is in doc/nmp/ottimizzazioni-timing-area.md;
   the short version is that the engine issues to banks in strict sequential
   order and cannot skip a busy one, so spreading the row activations over time
   means almost always having one bank blocked, which stalls the whole in-order
   stream. Batching them into one window is cheaper for THIS requester.        */
localparam       P_NMP_ROW_SKEW          = 0;

/* Block index space of one channel: 2^24 blocks of 32 B = 512 MiB */
localparam       P_NMP_BLK_ADDR_WIDTH    = 24;

/* Beats issued and not yet consumed. Since port v2 (2026-09-15) the address
   generator keeps one counter PER PSEUDO-CHANNEL, each bounded by
   P_RD_ID_BUFFER_LEN, the depth of the controller's read-id FIFO for that PS
   (no backpressure there). The total is only reported for statistics.      */
localparam       P_NMP_INFLIGHT_PS_MAX   = P_RD_ID_BUFFER_LEN;                     /* 64 per PS                       */
localparam       P_NMP_INFLIGHT_PS_WIDTH = $clog2(P_NMP_INFLIGHT_PS_MAX);          /* 6                               */
localparam       P_NMP_INFLIGHT_MAX      = 2 * P_RD_ID_BUFFER_LEN;                 /* 128                             */
localparam       P_NMP_INFLIGHT_WIDTH    = $clog2(P_NMP_INFLIGHT_MAX);             /* 7                               */

/* Entries of the token table. The table is indexed by t mod LEN, and an entry
   lives from the FIRST beat of its token that comes back to the LAST. The
   open entries cover a window of BLOCKS whose size depends neither on d nor
   on the element format:
   1. issue order: at most P_NMP_INFLIGHT_MAX = 128 blocks are in flight;
   2. return order: the two pseudo-channels and the sixteen banks return out
      of order, and after a refresh one PS can lag the other by ~100 cycles
      while the generator keeps issuing at ~1.3 blocks/cycle: ~130 blocks.
   A token is P_NMP_BLK_PER_ROW blocks (d/16 at fp16, d/32 at MXINT8), so the
   open tokens span ~260 / P_NMP_BLK_PER_ROW consecutive values: ~32 at fp16
   and ~65 at MXINT8 for d = 128. Two open tokens on the same entry are
   merged: one retires with a wrong score, the other never retires and the K
   pass deadlocks.
   LEN = 512 / P_NMP_BLK_PER_ROW: twice that span, and a power of two so the
   index stays a bit slice (d = 128: 64 at fp16, 128 at MXINT8). Floored at
   32, which only matters for large d, where the span is a handful of tokens.
   The table is not on any throughput path: its size does not change a cycle. */
localparam       P_NMP_TOK_TABLE_LEN     = ( ( 512 / P_NMP_BLK_PER_ROW ) > 32 ) ? ( 512 / P_NMP_BLK_PER_ROW ) : 32;
localparam       P_NMP_TOK_TABLE_WIDTH   = $clog2(P_NMP_TOK_TABLE_LEN);            /* 6 at fp16, 7 at MXINT8 (d = 128)*/

/* Head output: P_NMP_D_HEAD values */
localparam       P_NMP_OUT_IDX_WIDTH     = $clog2(P_NMP_D_HEAD);                   /* 7                               */

/**********************************************************************************/
/* BLOCK INDEX -> CONTROLLER ADDRESS (mapping policy 1 of HBM_channel_controller) */
/*   PC     = address[2]                                                          */
/*   bank   = address[6:3]                                                        */
/*   column = address[14:10]                                                      */
/*   row    = address[28:15]                                                      */
/* address[1:0], address[9:7] and address[31:29] are not decoded.                 */
/* A sequential walk on the block index alternates the two PS at every block,     */
/* changes bank every 2 blocks and changes row every 1024 blocks (32 KiB).        */
/**********************************************************************************/
/* Block -> channel address.

   Bit layout of the address the controller expects:
     [2]      pseudo-channel      [6:3]    bank inside the PS (16)
     [14:10]  column (32/row)     [28:15]  row

   P_NMP_ROW_SKEW (2026-09-16). With the plain mapping the bank sits in the
   LOW bits of blk, so all 32 bank instances reach the end of their row at the
   SAME block index: one row crossing then needs 32 activates back to back,
   and tFAW serializes them into ~108 idle cycles. Measured at S = 2048: 16
   rows per pass, ~1500 cycles lost out of 4149 above the floor.

   The skew gives bank b a column offset of b, by adding the bank index to the
   concatenated {row, column} field. Bank b then crosses its row at a
   different block index from bank b+1, so at any instant only a couple of
   banks are activating while the other thirty keep streaming.

   It stays a bijection: at a fixed bank the map is a shift by a constant,
   which is injective, and two blocks in different banks differ in the bank
   field anyway. The testbench builds its preload addresses with this same
   function, so memory content follows the mapping by construction.

   Cost: one 19-bit adder, off the critical path (which is the fp32
   conversion). Set P_NMP_ROW_SKEW = 0 to get the original mapping back.  */
function automatic logic [31:0] f_nmp_blk_to_addr (input logic [P_NMP_BLK_ADDR_WIDTH-1:0] blk);
    logic [31:0] address;
    logic [3:0]  bank;
    logic [P_NMP_BLK_ADDR_WIDTH-6:0] rowcol;     /* {row, column}, 19 bit */
    address        = 32'd0;
    bank           = blk[4:1];
    rowcol         = ( P_NMP_ROW_SKEW != 0 )
                   ? ( blk[P_NMP_BLK_ADDR_WIDTH-1:5]
                       + { { (P_NMP_BLK_ADDR_WIDTH-9) { 1'b0 } }, bank } )
                   :   blk[P_NMP_BLK_ADDR_WIDTH-1:5];
    address[2]     = blk[0];
    address[6:3]   = bank;
    address[14:10] = rowcol[4:0];
    address[28:15] = rowcol[18:5];
    return address;
endfunction

/******************************************************************************/
/* FP16 DECODE (synthesisable)                                                */
/* value = sig * 2^(exp - 10): sig = {1, m} for normals, {0, m} for zero and   */
/* subnormals (exp = -14). inf/nan are not expected and decode like a normal.  */
/******************************************************************************/
function automatic logic [P_NMP_SIG_W-1:0] f_nmp_fp16_sig (input logic [15:0] h);
    return { (h[14:10] != 5'd0), h[9:0] };
endfunction

function automatic logic signed [P_NMP_EXP_W-1:0] f_nmp_fp16_exp (input logic [15:0] h);
    if (h[14:10] == 5'd0) return -6'sd14;
    else                  return $signed({1'b0, h[14:10]}) - 6'sd15;
endfunction

/******************************************************************************/
/* FIXED-POINT ACCUMULATOR -> fp32, round to nearest even (synthesisable)     */
/* acc is two's complement, value = acc / 2^P_NMP_ACC_FRAC.                   */
/******************************************************************************/
function automatic logic [31:0] f_nmp_acc_to_fp32 (input logic signed [P_NMP_ACC_W-1:0] acc);
    logic                     s;
    logic [P_NMP_ACC_W-1:0]   mag;
    integer                   msb;                                       /* position of the leading one */
    integer                   e32;
    logic [P_NMP_ACC_W-1:0]   shifted;                                   /* leading one moved to bit 63 */
    logic [23:0]              m24;                                       /* 1 + 23 mantissa bits        */
    logic [24:0]              m25;
    logic [P_NMP_ACC_W-25:0]  rest;
    logic                     round_up;
    s   = acc[P_NMP_ACC_W-1];
    mag = s ? (~acc + 1'b1) : acc;
    if (mag == { P_NMP_ACC_W { 1'b0 } }) begin
        return 32'd0;
    end
    msb = 0;
    for (integer i = 0; i < P_NMP_ACC_W; i = i + 1) begin
        if (mag[i]) msb = i;
    end
    shifted  = mag << (P_NMP_ACC_W - 1 - msb);
    m24      = shifted[P_NMP_ACC_W-1 -: 24];
    rest     = shifted[P_NMP_ACC_W-25:0];
    round_up = rest[P_NMP_ACC_W-25] & ((rest[P_NMP_ACC_W-26:0] != { (P_NMP_ACC_W-25) { 1'b0 } }) | m24[0]);
    m25      = {1'b0, m24} + {24'd0, round_up};
    e32      = msb - P_NMP_ACC_FRAC + 127;
    if (m25[24]) begin                                                   /* mantissa overflow after rounding */
        m25 = 25'h800000;
        e32 = e32 + 1;
    end
    if (e32 >= 255) return {s, 8'hFF, 23'd0};
    if (e32 <= 0)   return {s, 31'd0};
    return {s, e32[7:0], m25[22:0]};
endfunction

/******************************************************************************/
/* The same conversion split in two registered halves (2026-09-18, timing).   */
/* Half 1: sign, magnitude, position of the leading one.                       */
/* Half 2: normalise, round, pack. f_nmp_acc_to_fp32(x) ==                      */
/*         f_nmp_acc_to_fp32_h2(f_nmp_acc_to_fp32_h1(x)) bit for bit: the body  */
/*         is the one above, cut after the leading-one search.                 */
/******************************************************************************/
typedef struct packed {
    logic                     s;
    logic                     zero;
    logic [6:0]               msb;
    logic [P_NMP_ACC_W-1:0]   mag;
} t_nmp_fp32_half;

function automatic t_nmp_fp32_half f_nmp_acc_to_fp32_h1 (input logic signed [P_NMP_ACC_W-1:0] acc);
    t_nmp_fp32_half h;
    integer         msb;
    h.s   = acc[P_NMP_ACC_W-1];
    h.mag = h.s ? (~acc + 1'b1) : acc;
    h.zero = (h.mag == { P_NMP_ACC_W { 1'b0 } });
    msb = 0;
    for (integer i = 0; i < P_NMP_ACC_W; i = i + 1) begin
        if (h.mag[i]) msb = i;
    end
    h.msb = msb[6:0];
    return h;
endfunction

function automatic logic [31:0] f_nmp_acc_to_fp32_h2 (input t_nmp_fp32_half h);
    integer                   msb;
    integer                   e32;
    logic [P_NMP_ACC_W-1:0]   shifted;
    logic [23:0]              m24;
    logic [24:0]              m25;
    logic [P_NMP_ACC_W-25:0]  rest;
    logic                     round_up;
    if (h.zero) begin
        return 32'd0;
    end
    msb      = h.msb;
    shifted  = h.mag << (P_NMP_ACC_W - 1 - msb);
    m24      = shifted[P_NMP_ACC_W-1 -: 24];
    rest     = shifted[P_NMP_ACC_W-25:0];
    round_up = rest[P_NMP_ACC_W-25] & ((rest[P_NMP_ACC_W-26:0] != { (P_NMP_ACC_W-25) { 1'b0 } }) | m24[0]);
    m25      = {1'b0, m24} + {24'd0, round_up};
    e32      = msb - P_NMP_ACC_FRAC + 127;
    if (m25[24]) begin
        m25 = 25'h800000;
        e32 = e32 + 1;
    end
    if (e32 >= 255) return {h.s, 8'hFF, 23'd0};
    if (e32 <= 0)   return {h.s, 31'd0};
    return {h.s, e32[7:0], m25[22:0]};
endfunction

/******************************************************************************/
/* fp32 in (0, 1] -> unsigned Q1.31 (truncation)                              */
/* p_fixed = floor(p * 2^31); p = 1.0 -> 2^31; bits below 2^-31 are dropped.  */
/******************************************************************************/
function automatic logic [P_NMP_P_FIXED_W-1:0] f_nmp_fp32_to_q31 (input logic [31:0] f);
    logic [23:0] sig;
    integer      sh;                                                     /* sig * 2^(e-127-23) * 2^31 = sig << (e-119) */
    if (f[30:23] == 8'd0) return { P_NMP_P_FIXED_W { 1'b0 } };
    sig = {1'b1, f[22:0]};
    sh  = integer'(f[30:23]) - 119;
    if (sh >= 0) return P_NMP_P_FIXED_W'(sig) << sh;
    else if (sh > -24) return P_NMP_P_FIXED_W'(sig) >> (-sh);
    else return { P_NMP_P_FIXED_W { 1'b0 } };
endfunction


`endif // NMP_ACCELERATOR_SVH__
