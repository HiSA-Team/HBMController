`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/******************************************************************************/
/* NMP SCORE SCALER (K pass): accumulator -> s', fixed point                  */
/*                                                                            */
/* The token table hands out the exact integer dot product of one token,      */
/* acc = q . k_t, on the accumulator grid (Q31.32: value = acc / 2^32).       */
/* The softmax needs                                                          */
/*                                                                            */
/*     p_t = e^(s_t - m)          with  s_t = (q . k_t) / sqrt(d)             */
/*                                                                            */
/* which the engine computes in base 2, because 2^x costs a shift plus a      */
/* small table while e^x does not exist in hardware:                          */
/*                                                                            */
/*     p_t = 2^(s'_t - m')        with  s'_t = acc_t * C,  C = log2(e)/sqrt(d)*/
/*                                                                            */
/* One constant absorbs both the model scale (1/sqrt(d)) and the change of    */
/* base (log2 e), because they multiply the same number. The module sits at   */
/* the output of the token table: at most one score per cycle, one multiplier */
/* for the whole engine.                                                      */
/*                                                                            */
/* Formats (Qm.n = m integer bits, n fractional bits, value = X / 2^n):       */
/*     acc_i      Q31.32  signed, 64 bit   (the accumulator grid)             */
/*     LP_SCALE   Q0.32   unsigned value, carried in a 33-bit signed word     */
/*     product    Q32.64  signed, 97 bit   (fractional bits add up)           */
/*     score_o    Q15.16  signed, 32 bit   (+-32768, step 2^-16)              */
/*                                                                            */
/* Hence the right shift of 32 + 32 - 16 = 48 bits. The 97-bit intermediate   */
/* is needed: the product of a 36-bit accumulator by a 30-bit constant        */
/* already takes 65 bits, and SystemVerilog sizes the multiply from the       */
/* assignment context, so a narrower target would wrap it.                    */
/*                                                                            */
/* Every operand is signed so that >>> propagates the sign on its own. The    */
/* shift truncates toward -infinity (floor), as the Python reference does.    */
/*                                                                            */
/* s' saturates for |q . k_t| > ~2.6e5, far above anything an LLM produces    */
/* but reachable with synthetic stress vectors. A saturated score is clamped  */
/* to the largest or smallest Q15.16 value and reported in simulation.        */
/*                                                                            */
/* The product is built from DSP-sized pieces. C is below 2^30 for every      */
/* supported head dimension, and a DSP multiplies 27 x 18 bits (signed), so:  */
/*                                                                            */
/*   acc = a2 * 2^52 + a1 * 2^26 + a0     a0 = acc[25:0], a1 = acc[51:26]     */
/*                                        (unsigned), a2 = acc[63:52] (signed)*/
/*   C   = c1 * 2^17 + c0                 c0 = C[16:0], c1 = C[29:17]         */
/*                                                                            */
/*   acc * C = t0 + t1*2^26 + t2*2^52,   ti = ai * C = ai*c0 + ai*c1*2^17     */
/*                                                                            */
/* Each of the six ai * cj is one DSP (A = ai, B = cj, a constant), with its  */
/* M and P registers. The partial products are then added in a tree of three  */
/* registered levels: the three ti, then t0 + t1 * 2^26, then the full        */
/* product. The sum of the partial products is the product itself, bit for    */
/* bit.                                                                       */
/*                                                                            */
/* Eight pipeline stages, one score per cycle:                                */
/*   1 : chunks of acc (DSP A input)                                          */
/*   2 : ai * cj                          (DSP multiplier, M register)        */
/*   3 : ai * cj                          (DSP P register)                    */
/*   4 : ti = ai * c0 + ai * c1 * 2^17                                        */
/*   5 : t0 + t1 * 2^26                                                       */
/*   6 : exact product acc * C                                                */
/*   7 : shift back to P_SCORE_FRAC fractional bits, saturation verdict       */
/*   8 : clamp, output register                                               */
/* The data registers of stages 1 to 6 have no reset: the registers inside a  */
/* DSP block only have a synchronous reset, and the data are only read when   */
/* the valid bit travelling with them is set. The token index travels with    */
/* the score.                                                                 */
/******************************************************************************/

module nmp_score_scaler #(
    parameter int P_SCORE_W    = 32,                            /* width of s'                            */
    parameter int P_SCORE_FRAC = 16                             /* its fractional bits                    */
) (
    input  logic                              clock_i,
    input  logic                              reset_ni,

    /* One accumulated dot product per cycle, from the token table */
    input  logic                              valid_i,
    input  logic [P_NMP_SEQ_WIDTH-1:0]        tok_i,
    input  logic signed [P_NMP_ACC_W-1:0]     acc_i,            /* q . k_t, Q31.32                        */

    /* The scaled score, eight cycles later */
    output logic                              valid_o,
    output logic [P_NMP_SEQ_WIDTH-1:0]        tok_o,
    output logic signed [P_SCORE_W-1:0]       score_o           /* s'_t, Q15.16                           */
);

localparam int                 LP_SCALE_FRAC  = 32;                                              /* fractional bits of C          */
localparam int                 LP_PROD_W      = P_NMP_ACC_W + 33;                                /* 97: no wrap possible          */
localparam int                 LP_SCORE_SHIFT = P_NMP_ACC_FRAC + LP_SCALE_FRAC - P_SCORE_FRAC;   /* 32 + 32 - 16 = 48             */

localparam logic signed [P_SCORE_W-1:0] LP_SCORE_MIN = { 1'b1, { (P_SCORE_W-1) { 1'b0 } } };
localparam logic signed [P_SCORE_W-1:0] LP_SCORE_MAX = { 1'b0, { (P_SCORE_W-1) { 1'b1 } } };

/* Pieces of the operands */
localparam int                 LP_A_W   = 26;                                 /* a0, a1: unsigned, DSP A port is 27-bit signed */
localparam int                 LP_A2_W  = P_NMP_ACC_W - 2 * LP_A_W;           /* a2: signed, 12 bits                           */
localparam int                 LP_C_SIG = 30;                                 /* significant bits of C                         */
localparam int                 LP_C0_W  = 17;                                 /* c0: unsigned, DSP B port is 18-bit signed     */
localparam int                 LP_C1_W  = LP_C_SIG - LP_C0_W;                 /* c1: unsigned, 13 bits                         */
localparam logic [LP_C0_W-1:0] LP_C0    = P_NMP_SCALE_Q32[LP_C0_W-1:0];
localparam logic [LP_C1_W-1:0] LP_C1    = P_NMP_SCALE_Q32[LP_C_SIG-1:LP_C0_W];

/* Widths of the partial products and of the sums */
localparam int                 LP_P0_W  = LP_A_W  + LP_C0_W;                  /* a0*c0, a1*c0: 43 bits, unsigned               */
localparam int                 LP_P1_W  = LP_A_W  + LP_C1_W;                  /* a0*c1, a1*c1: 39 bits, unsigned               */
localparam int                 LP_P20_W = LP_A2_W + LP_C0_W + 1;              /* a2*c0: 30 bits, signed                        */
localparam int                 LP_P21_W = LP_A2_W + LP_C1_W + 1;              /* a2*c1: 26 bits, signed                        */
localparam int                 LP_T_W   = LP_A_W  + LP_C_SIG;                 /* t0, t1: 56 bits, unsigned                     */
localparam int                 LP_T2_W  = LP_A2_W + LP_C_SIG;                 /* t2: 42 bits, signed                           */
localparam int                 LP_U_W   = 2 * LP_A_W + LP_C_SIG;              /* t0 + t1*2^26: 82 bits, unsigned               */

// synthesis translate_off
initial begin
    /* A head dimension with no row in the P_NMP_SCALE_Q32 table leaves the
       constant at zero, which scales every score to zero and produces a
       uniform softmax instead of an error. Catch it at elaboration.        */
    if ( P_NMP_SCALE_Q32 == 32'h0000_0000 ) begin
        $fatal(1, "nmp_score_scaler: no P_NMP_SCALE_Q32 row for d = %0d - add it in nmp_accelerator.svh",
               P_NMP_D_HEAD);
    end
    /* The decomposition of C uses LP_C_SIG bits */
    if ( P_NMP_SCALE_Q32 >= ( 32'd1 << LP_C_SIG ) ) begin
        $fatal(1, "nmp_score_scaler: C = 0x%08x does not fit in %0d bits", P_NMP_SCALE_Q32, LP_C_SIG);
    end
    /* a2 must fit the 27-bit signed A port of a DSP */
    if ( LP_A2_W < 1 || LP_A2_W > 27 ) begin
        $fatal(1, "nmp_score_scaler: P_NMP_ACC_W = %0d leaves a top piece of %0d bits", P_NMP_ACC_W, LP_A2_W);
    end
end
// synthesis translate_on

/* valid and token, one register per stage */
logic [7:1]                    r_valid;
logic [P_NMP_SEQ_WIDTH-1:0]    r_tok [7:1];

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_valid <= { 7 { 1'b0 } };
        for ( integer k = 1; k <= 7; k = k + 1 ) begin
            r_tok[k] <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        end
    end
    else begin
        r_valid[1] <= valid_i;
        r_tok[1]   <= tok_i;
        for ( integer k = 2; k <= 7; k = k + 1 ) begin
            r_valid[k] <= r_valid[k-1];
            r_tok[k]   <= r_tok[k-1];
        end
    end
end

/**************************************/
/* STAGE 1: pieces of acc             */
/**************************************/
logic [LP_A_W-1:0]             r1_a0;
logic [LP_A_W-1:0]             r1_a1;
logic signed [LP_A2_W-1:0]     r1_a2;

always @ ( posedge clock_i ) begin
    r1_a0 <= acc_i[LP_A_W-1:0];
    r1_a1 <= acc_i[2*LP_A_W-1:LP_A_W];
    r1_a2 <= acc_i[P_NMP_ACC_W-1:2*LP_A_W];
end

/**************************************/
/* STAGES 2-3: partial products (DSP) */
/**************************************/
(* use_dsp = "yes" *) logic [LP_P0_W-1:0]         r2_p00;    /* a0 * c0, M register */
(* use_dsp = "yes" *) logic [LP_P1_W-1:0]         r2_p01;    /* a0 * c1             */
(* use_dsp = "yes" *) logic [LP_P0_W-1:0]         r2_p10;    /* a1 * c0             */
(* use_dsp = "yes" *) logic [LP_P1_W-1:0]         r2_p11;    /* a1 * c1             */
(* use_dsp = "yes" *) logic signed [LP_P20_W-1:0] r2_p20;    /* a2 * c0             */
(* use_dsp = "yes" *) logic signed [LP_P21_W-1:0] r2_p21;    /* a2 * c1             */

logic [LP_P0_W-1:0]            r3_p00;                       /* P registers         */
logic [LP_P1_W-1:0]            r3_p01;
logic [LP_P0_W-1:0]            r3_p10;
logic [LP_P1_W-1:0]            r3_p11;
logic signed [LP_P20_W-1:0]    r3_p20;
logic signed [LP_P21_W-1:0]    r3_p21;

always @ ( posedge clock_i ) begin
    r2_p00 <= r1_a0 * LP_C0;
    r2_p01 <= r1_a0 * LP_C1;
    r2_p10 <= r1_a1 * LP_C0;
    r2_p11 <= r1_a1 * LP_C1;
    r2_p20 <= r1_a2 * $signed( { 1'b0, LP_C0 } );
    r2_p21 <= r1_a2 * $signed( { 1'b0, LP_C1 } );

    r3_p00 <= r2_p00;
    r3_p01 <= r2_p01;
    r3_p10 <= r2_p10;
    r3_p11 <= r2_p11;
    r3_p20 <= r2_p20;
    r3_p21 <= r2_p21;
end

/**************************************/
/* STAGES 4-6: adder tree             */
/**************************************/
logic [LP_T_W-1:0]             r4_t0;                        /* a0 * C              */
logic [LP_T_W-1:0]             r4_t1;                        /* a1 * C              */
logic signed [LP_T2_W-1:0]     r4_t2;                        /* a2 * C              */

logic [LP_U_W-1:0]             r5_u;                         /* t0 + t1 * 2^26      */
logic signed [LP_T2_W-1:0]     r5_t2;

logic signed [LP_PROD_W-1:0]   r6_prod;                      /* acc * C, Q32.64, exact */

always @ ( posedge clock_i ) begin
    r4_t0   <= LP_T_W'( r3_p00 ) + ( LP_T_W'( r3_p01 ) << LP_C0_W );
    r4_t1   <= LP_T_W'( r3_p10 ) + ( LP_T_W'( r3_p11 ) << LP_C0_W );
    r4_t2   <= LP_T2_W'( r3_p20 ) + ( LP_T2_W'( r3_p21 ) <<< LP_C0_W );

    r5_u    <= LP_U_W'( r4_t0 ) + ( LP_U_W'( r4_t1 ) << LP_A_W );
    r5_t2   <= r4_t2;

    r6_prod <= $signed( LP_PROD_W'( r5_u ) ) + ( LP_PROD_W'( r5_t2 ) <<< ( 2 * LP_A_W ) );
end

/********************************************/
/* STAGE 7: shift back, saturation verdict  */
/********************************************/
/* Only the bits the clamp reads are kept, not the whole product. */
logic signed [P_SCORE_W-1:0]   r7_low;                                                           /* Q15.16 if it fits             */
logic                          r7_neg;                                                           /* sign of the aligned value     */
logic                          r7_sat;                                                           /* s' does not fit in P_SCORE_W  */

logic signed [LP_PROD_W-1:0]   score_shifted;                                                    /* Q_.16, value in the low bits  */
logic                          score_sat;
logic signed [P_SCORE_W-1:0]   score_scaled;                                                     /* Q15.16                        */

/* Back to P_SCORE_FRAC fractional bits. Arithmetic shift: the sign extends
   itself. The value fits in a P_SCORE_W-bit signed word only when every bit
   above the sign position is a copy of it: all ones, or all zeros.           */
assign score_shifted = r6_prod >>> LP_SCORE_SHIFT;
assign score_sat     = ~( ( &score_shifted[LP_PROD_W-1:P_SCORE_W-1] ) | ( ~|score_shifted[LP_PROD_W-1:P_SCORE_W-1] ) );

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r7_low <= { P_SCORE_W { 1'b0 } };
        r7_neg <= 1'b0;
        r7_sat <= 1'b0;
    end
    else begin
        r7_low <= score_shifted[P_SCORE_W-1:0];
        r7_neg <= score_shifted[LP_PROD_W-1];
        r7_sat <= score_sat;
    end
end

/**************************************/
/* STAGE 8: clamp, output register    */
/**************************************/
/* Clamp instead of wrapping: a wrapped score would reorder the softmax, a
   clamped one only flattens the tail                                         */
assign score_scaled = r7_sat ? ( r7_neg ? LP_SCORE_MIN : LP_SCORE_MAX )
                             : r7_low;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        valid_o <= 1'b0;
        tok_o   <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        score_o <= { P_SCORE_W { 1'b0 } };
    end
    else begin
        valid_o <= r_valid[7];
        tok_o   <= r_tok[7];
        score_o <= score_scaled;
    end
end

`ifdef DEBUG
always @ ( posedge clock_i ) begin
    if ( reset_ni == 1'b1 && r_valid[7] && r7_sat ) begin
        $display("[ NMP SCALER ]: WARNING score of token %0d saturated (aligned 0x%08x, neg %0d) at %0t",
                 r_tok[7], r7_low, r7_neg, $time);
    end
end
`endif

endmodule
