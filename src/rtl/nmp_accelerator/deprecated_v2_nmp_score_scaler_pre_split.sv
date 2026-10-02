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
/* Three pipeline stages, one score per cycle:                                */
/*   1 : exact product acc * C                                                */
/*   2 : shift back to P_SCORE_FRAC fractional bits, saturation verdict       */
/*   3 : clamp, output register                                               */
/* The token index travels with the score.                                    */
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

    /* The scaled score, three cycles later */
    output logic                              valid_o,
    output logic [P_NMP_SEQ_WIDTH-1:0]        tok_o,
    output logic signed [P_SCORE_W-1:0]       score_o           /* s'_t, Q15.16                           */
);

/* C = log2(e) / sqrt(d) in Q0.32, sign extended to 33 bits (MSB = 0) */
localparam logic signed [32:0] LP_SCALE       = { 1'b0, P_NMP_SCALE_Q32 };
localparam int                 LP_SCALE_FRAC  = 32;                                              /* fractional bits of C          */
localparam int                 LP_PROD_W      = P_NMP_ACC_W + 33;                                /* 97: no wrap possible          */
localparam int                 LP_SCORE_SHIFT = P_NMP_ACC_FRAC + LP_SCALE_FRAC - P_SCORE_FRAC;   /* 32 + 32 - 16 = 48             */

localparam logic signed [P_SCORE_W-1:0] LP_SCORE_MIN = { 1'b1, { (P_SCORE_W-1) { 1'b0 } } };
localparam logic signed [P_SCORE_W-1:0] LP_SCORE_MAX = { 1'b0, { (P_SCORE_W-1) { 1'b1 } } };

// synthesis translate_off
initial begin
    /* A head dimension with no row in the P_NMP_SCALE_Q32 table leaves the
       constant at zero, which scales every score to zero and produces a
       uniform softmax instead of an error. Catch it at elaboration.        */
    if ( P_NMP_SCALE_Q32 == 32'h0000_0000 ) begin
        $fatal(1, "nmp_score_scaler: no P_NMP_SCALE_Q32 row for d = %0d - add it in nmp_accelerator.svh",
               P_NMP_D_HEAD);
    end
end
// synthesis translate_on

/* stage 1: the exact product */
logic signed [LP_PROD_W-1:0]   s1_prod;                                                          /* Q32.64, exact                 */
logic                          s1_valid;
logic [P_NMP_SEQ_WIDTH-1:0]    s1_tok;

/* stage 2: aligned to P_SCORE_FRAC fractional bits, and the saturation verdict.
   Only the bits the clamp reads are kept, not the whole product.             */
logic signed [P_SCORE_W-1:0]   s2_low;                                                           /* Q15.16 if it fits             */
logic                          s2_neg;                                                           /* sign of the aligned value     */
logic                          s2_sat;                                                           /* s' does not fit in P_SCORE_W  */
logic                          s2_valid;
logic [P_NMP_SEQ_WIDTH-1:0]    s2_tok;

logic signed [LP_PROD_W-1:0]   score_shifted;                                                    /* Q_.16, value in the low bits  */
logic                          score_sat;
logic signed [P_SCORE_W-1:0]   score_scaled;                                                     /* Q15.16                        */

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        s1_prod  <= { LP_PROD_W { 1'b0 } };
        s1_valid <= 1'b0;
        s1_tok   <= { P_NMP_SEQ_WIDTH { 1'b0 } };
    end
    else begin
        /* Exact product: 64-bit signed accumulator by the 33-bit signed constant */
        s1_prod  <= acc_i * LP_SCALE;
        s1_valid <= valid_i;
        s1_tok   <= tok_i;
    end
end

/* Back to P_SCORE_FRAC fractional bits. Arithmetic shift: the sign extends
   itself. The value fits in a P_SCORE_W-bit signed word only when every bit
   above the sign position is a copy of it: all ones, or all zeros.           */
assign score_shifted = s1_prod >>> LP_SCORE_SHIFT;
assign score_sat     = ~( ( &score_shifted[LP_PROD_W-1:P_SCORE_W-1] ) | ( ~|score_shifted[LP_PROD_W-1:P_SCORE_W-1] ) );

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        s2_low   <= { P_SCORE_W { 1'b0 } };
        s2_neg   <= 1'b0;
        s2_sat   <= 1'b0;
        s2_valid <= 1'b0;
        s2_tok   <= { P_NMP_SEQ_WIDTH { 1'b0 } };
    end
    else begin
        s2_low   <= score_shifted[P_SCORE_W-1:0];
        s2_neg   <= score_shifted[LP_PROD_W-1];
        s2_sat   <= score_sat;
        s2_valid <= s1_valid;
        s2_tok   <= s1_tok;
    end
end

/* Clamp instead of wrapping: a wrapped score would reorder the softmax, a
   clamped one only flattens the tail                                         */
assign score_scaled = s2_sat ? ( s2_neg ? LP_SCORE_MIN : LP_SCORE_MAX )
                             : s2_low;

/* stage 3: output register */
always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        valid_o <= 1'b0;
        tok_o   <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        score_o <= { P_SCORE_W { 1'b0 } };
    end
    else begin
        valid_o <= s2_valid;
        tok_o   <= s2_tok;
        score_o <= score_scaled;
    end
end

`ifdef DEBUG
always @ ( posedge clock_i ) begin
    if ( reset_ni == 1'b1 && s2_valid && s2_sat ) begin
        $display("[ NMP SCALER ]: WARNING score of token %0d saturated (aligned 0x%08x, neg %0d) at %0t",
                 s2_tok, s2_low, s2_neg, $time);
    end
end
`endif

endmodule
