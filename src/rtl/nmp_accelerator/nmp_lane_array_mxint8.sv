`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/******************************************************************************/
/* NMP LANE ARRAY, MXINT8 (32 lanes, one pseudo-channel)                      */
/*                                                                            */
/* Consumes one beat per cycle from one PS, in any order, in one of two modes.*/
/* A beat is one MXINT8 block: 32 int8 elements that share one E8M0 scale.    */
/*   K mode : lane i multiplies q[32j+i] by k_t[32j+i] (int8 x int8); the 32  */
/*            products are summed as integers and the sum is placed on the    */
/*            fixed-point grid once, by the two block scales (the             */
/*            contribution of this beat to q . k_t)                           */
/*   V mode : lane i multiplies p_t (Q1.31) by v_t[32j+i] (int8); each        */
/*            product is placed on the grid by the block scale of v and       */
/*            output one per lane, to be added to o[32j .. 32j+31]            */
/*                                                                            */
/* Arithmetic (all integer):                                                  */
/*   element value = P * 2^(c - 127 - 6), P int8, c the E8M0 code of its     */
/*   block                                                                    */
/*   K: sum_i Pq_i * Pk_i is exact (|sum| <= 2^19); its value is            */
/*      sum * 2^(cq + ck - 254 - 12), so on the grid (P_NMP_ACC_FRAC          */
/*      fractional bits) it is shifted by cq + ck - 266 + FRAC                */
/*   V: p_fixed * Pv is exact (40 bits); its value is                        */
/*      p_fixed * Pv * 2^(cv - 127 - 6 - 31), shifted by cv - 164 + FRAC     */
/*   A shift to the left keeps the value exact; a shift to the right          */
/*   truncates toward zero. A value that does not fit in the 64-bit grid      */
/*   raises overflow_o (sticky).                                              */
/*                                                                            */
/* Pipeline, 5 cycles from input to output:                                   */
/*   stage 0  input registers                                                 */
/*   stage 1  magnitude products (one multiplier per lane, shared by the two  */
/*            modes) and the shift amount of the beat                         */
/*   stage 2  K: signed products, 8 sums of 4    V: per-lane shift to grid    */
/*   stage 3a K: sum of the 8                    V: register                  */
/*   stage 3b K: shift of the sum to the grid    V: register                  */
/******************************************************************************/

module nmp_lane_array_mxint8 (
    input  logic                              clock_i,
    input  logic                              reset_ni,

    /* Beat input */
    input  logic                              beat_valid_i,
    input  logic [P_DATA_WIDTH-1:0]           beat_data_i,      /* 32 int8, element i at [8i+7:8i]       */
    input  logic [P_NMP_MX_SCALE_W-1:0]       beat_scale_i,     /* E8M0 code of the block of the beat    */
    input  logic [P_NMP_SEQ_WIDTH-1:0]        beat_tok_i,       /* token t                               */
    input  logic [P_NMP_BLK_IDX_WIDTH-1:0]    beat_blk_i,       /* block j inside k_t / v_t              */
    input  logic                              mode_v_i,         /* 0: K pass - 1: V pass                 */
    input  logic [P_DATA_WIDTH-1:0]           q_chunk_i,        /* q[32j .. 32j+31] (K mode)             */
    input  logic [P_NMP_MX_SCALE_W-1:0]       q_scale_i,        /* E8M0 code of q block j (K mode)       */
    input  logic [P_NMP_P_FIXED_W-1:0]        p_fixed_i,        /* p_t as Q1.31 (V mode)                 */

    /* Output, 5 cycles later */
    output logic                                       out_valid_o,
    output logic [P_NMP_SEQ_WIDTH-1:0]                 out_tok_o,
    output logic [P_NMP_BLK_IDX_WIDTH-1:0]             out_blk_o,
    output logic                                       out_mode_v_o,
    output logic signed [P_NMP_ACC_W-1:0]              partial_o,        /* K: block sum on the grid                     */
    output logic [P_NMP_ELEM_PER_BEAT*P_NMP_ACC_W-1:0] prod_o,           /* V: product of lane i on the grid at [64i +: 64] */
    output logic                                       overflow_o        /* sticky: a value did not fit in the grid      */
);

localparam int LP_LANES    = P_NMP_ELEM_PER_BEAT;                                     /* 32                               */
localparam int LP_MAG_W    = P_NMP_ELEM_WIDTH;                                        /* |int8| <= 128 fits in 8 bits     */
localparam int LP_PROD_W   = P_NMP_P_FIXED_W + LP_MAG_W;                              /* 40: p_fixed * |Pv|               */
localparam int LP_KPROD_W  = 2 * LP_MAG_W + 1;                                        /* 17: signed Pq * Pk               */
localparam int LP_KQUAD_W  = LP_KPROD_W + 2;                                          /* 19: sum of 4                     */
localparam int LP_KSUM_W   = LP_KPROD_W + 5;                                          /* 22: sum of 32                    */
localparam int LP_N_QUAD   = LP_LANES / 4;                                            /* 8                                */
localparam int LP_SHIFT_W  = 10;                                                      /* shift amount, signed             */

/* Shift to the grid: K  cq + ck - 2*(127 + 6) + FRAC
                      V  cv - (127 + 6) - 31 + FRAC                            */
localparam logic signed [LP_SHIFT_W-1:0] LP_K_OFFSET =
    LP_SHIFT_W'(P_NMP_ACC_FRAC - 2 * ( P_NMP_MX_SCALE_BIAS + P_NMP_MX_ELEM_FRAC ));
localparam logic signed [LP_SHIFT_W-1:0] LP_V_OFFSET =
    LP_SHIFT_W'(P_NMP_ACC_FRAC - P_NMP_MX_SCALE_BIAS - P_NMP_MX_ELEM_FRAC - P_NMP_P_FIXED_FRAC);

/**************************************/
/* STAGE 0: input registers            */
/**************************************/
logic                              r0_valid;
logic [P_DATA_WIDTH-1:0]           r0_beat;
logic [P_NMP_MX_SCALE_W-1:0]       r0_scale;
logic [P_NMP_SEQ_WIDTH-1:0]        r0_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    r0_blk;
logic                              r0_mode_v;
logic [P_DATA_WIDTH-1:0]           r0_q;
logic [P_NMP_MX_SCALE_W-1:0]       r0_q_scale;
logic [P_NMP_P_FIXED_W-1:0]        r0_p;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r0_valid   <= 1'b0;
        r0_beat    <= { P_DATA_WIDTH { 1'b0 } };
        r0_scale   <= { P_NMP_MX_SCALE_W { 1'b0 } };
        r0_tok     <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r0_blk     <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r0_mode_v  <= 1'b0;
        r0_q       <= { P_DATA_WIDTH { 1'b0 } };
        r0_q_scale <= { P_NMP_MX_SCALE_W { 1'b0 } };
        r0_p       <= { P_NMP_P_FIXED_W { 1'b0 } };
    end
    else begin
        r0_valid   <= beat_valid_i;
        r0_beat    <= beat_data_i;
        r0_scale   <= beat_scale_i;
        r0_tok     <= beat_tok_i;
        r0_blk     <= beat_blk_i;
        r0_mode_v  <= mode_v_i;
        r0_q       <= q_chunk_i;
        r0_q_scale <= q_scale_i;
        r0_p       <= p_fixed_i;
    end
end

/********************************************/
/* STAGE 1: magnitude products, beat shift  */
/********************************************/
/* One multiplier per lane, shared by the two modes: K multiplies |Pq| by
   |Pk|, V multiplies p_fixed by |Pv|. The sign is kept apart.               */
logic                                  r1_valid;
logic [P_NMP_SEQ_WIDTH-1:0]            r1_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]        r1_blk;
logic                                  r1_mode_v;
logic [LP_LANES*LP_PROD_W-1:0]         r1_prod;            /* |product| of lane i at [40i +: 40]      */
logic [LP_LANES-1:0]                   r1_sign;
logic signed [LP_SHIFT_W-1:0]          r1_shift;           /* shift to the grid, same for all lanes   */

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r1_valid  <= 1'b0;
        r1_tok    <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r1_blk    <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r1_mode_v <= 1'b0;
        r1_prod   <= { LP_LANES*LP_PROD_W { 1'b0 } };
        r1_sign   <= { LP_LANES { 1'b0 } };
        r1_shift  <= { LP_SHIFT_W { 1'b0 } };
    end
    else begin
        logic [LP_MAG_W-1:0]            qa;
        logic [LP_MAG_W-1:0]            db;
        logic [LP_MAG_W-1:0]            mag_q;
        logic [LP_MAG_W-1:0]            mag_d;
        logic [P_NMP_P_FIXED_W-1:0]     opa;
        r1_valid  <= r0_valid;
        r1_tok    <= r0_tok;
        r1_blk    <= r0_blk;
        r1_mode_v <= r0_mode_v;
        for ( integer i = 0; i < LP_LANES; i = i + 1 ) begin
            qa    = r0_q   [i*LP_MAG_W +: LP_MAG_W];
            db    = r0_beat[i*LP_MAG_W +: LP_MAG_W];
            mag_q = qa[LP_MAG_W-1] ? ( ~qa + 1'b1 ) : qa;             /* -128 -> 128 */
            mag_d = db[LP_MAG_W-1] ? ( ~db + 1'b1 ) : db;
            if ( r0_mode_v ) begin
                opa        = r0_p;
                r1_sign[i] <= db[LP_MAG_W-1];                         /* p_t is never negative */
            end
            else begin
                opa        = { { (P_NMP_P_FIXED_W-LP_MAG_W) { 1'b0 } }, mag_q };
                r1_sign[i] <= qa[LP_MAG_W-1] ^ db[LP_MAG_W-1];
            end
            r1_prod[i*LP_PROD_W +: LP_PROD_W] <= opa * mag_d;
        end
        if ( r0_mode_v ) begin
            r1_shift <= $signed({ 2'b00, r0_scale }) + LP_V_OFFSET;
        end
        else begin
            r1_shift <= $signed({ 2'b00, r0_q_scale }) + $signed({ 2'b00, r0_scale }) + LP_K_OFFSET;
        end
    end
end

/******************************************************************/
/* STAGE 2: K signed products, 8 sums of 4 / V per-lane shift     */
/******************************************************************/
logic                                          r2_valid;
logic [P_NMP_SEQ_WIDTH-1:0]                    r2_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]                r2_blk;
logic                                          r2_mode_v;
logic signed [LP_SHIFT_W-1:0]                  r2_shift;
logic [LP_N_QUAD*LP_KQUAD_W-1:0]               r2_quad;        /* K: signed sum of lanes 4g .. 4g+3   */
logic [LP_LANES*P_NMP_ACC_W-1:0]               r2_aligned;     /* V: signed product of lane i on grid */
logic                                          r2_overflow;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r2_valid    <= 1'b0;
        r2_tok      <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r2_blk      <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r2_mode_v   <= 1'b0;
        r2_shift    <= { LP_SHIFT_W { 1'b0 } };
        r2_quad     <= { LP_N_QUAD*LP_KQUAD_W { 1'b0 } };
        r2_aligned  <= { LP_LANES*P_NMP_ACC_W { 1'b0 } };
        r2_overflow <= 1'b0;
    end
    else begin
        logic [LP_PROD_W-1:0]                prod;
        logic [LP_SHIFT_W-1:0]               sh_mag;
        logic [P_NMP_ACC_W+LP_PROD_W-1:0]    wide;                     /* room for the left shift */
        logic [P_NMP_ACC_W-1:0]              mag;
        logic                                ovf;
        logic signed [LP_KPROD_W-1:0]        kprod;
        logic signed [LP_KQUAD_W-1:0]        qsum;
        r2_valid    <= r1_valid;
        r2_tok      <= r1_tok;
        r2_blk      <= r1_blk;
        r2_mode_v   <= r1_mode_v;
        r2_shift    <= r1_shift;
        r2_overflow <= 1'b0;

        /* K: signed products of the 32 lanes, summed by 4 */
        for ( integer g = 0; g < LP_N_QUAD; g = g + 1 ) begin
            qsum = { LP_KQUAD_W { 1'b0 } };
            for ( integer i = 4*g; i < 4*g + 4; i = i + 1 ) begin
                kprod = $signed({ 1'b0, r1_prod[i*LP_PROD_W +: LP_KPROD_W-1] });
                kprod = r1_sign[i] ? -kprod : kprod;
                qsum  = qsum + LP_KQUAD_W'(kprod);
            end
            r2_quad[g*LP_KQUAD_W +: LP_KQUAD_W] <= qsum;
        end

        /* V: every product shifted to the grid by the same amount */
        for ( integer i = 0; i < LP_LANES; i = i + 1 ) begin
            prod = r1_prod[i*LP_PROD_W +: LP_PROD_W];
            if ( r1_shift >= 0 ) begin
                sh_mag = r1_shift;
                if ( sh_mag >= LP_SHIFT_W'(P_NMP_ACC_W) ) begin
                    mag = { P_NMP_ACC_W { 1'b0 } };
                    ovf = ( prod != { LP_PROD_W { 1'b0 } } );
                end
                else begin
                    wide = { { P_NMP_ACC_W { 1'b0 } }, prod } << sh_mag;
                    mag  = wide[P_NMP_ACC_W-1:0];
                    ovf  = ( wide[P_NMP_ACC_W+LP_PROD_W-1:P_NMP_ACC_W-1] != { (LP_PROD_W+1) { 1'b0 } } );  /* must fit in 63 bits */
                end
            end
            else begin
                sh_mag = -r1_shift;
                mag    = { { (P_NMP_ACC_W-LP_PROD_W) { 1'b0 } }, prod } >> sh_mag;   /* truncation toward zero */
                ovf    = 1'b0;
            end
            if ( r1_valid && r1_mode_v && ovf ) begin
                r2_overflow <= 1'b1;
            end
            r2_aligned[i*P_NMP_ACC_W +: P_NMP_ACC_W] <= r1_sign[i] ? -mag : mag;
        end
    end
end

/***********************************************/
/* STAGE 3a: K sum of the 8 / V register       */
/***********************************************/
logic                                          r3_valid;
logic [P_NMP_SEQ_WIDTH-1:0]                    r3_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]                r3_blk;
logic                                          r3_mode_v;
logic signed [LP_SHIFT_W-1:0]                  r3_shift;
logic signed [LP_KSUM_W-1:0]                   r3_sum;         /* K: integer sum of the 32 products   */
logic [LP_LANES*P_NMP_ACC_W-1:0]               r3_prod;
logic                                          r3_overflow;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r3_valid    <= 1'b0;
        r3_tok      <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r3_blk      <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r3_mode_v   <= 1'b0;
        r3_shift    <= { LP_SHIFT_W { 1'b0 } };
        r3_sum      <= { LP_KSUM_W { 1'b0 } };
        r3_prod     <= { LP_LANES*P_NMP_ACC_W { 1'b0 } };
        r3_overflow <= 1'b0;
    end
    else begin
        logic signed [LP_KSUM_W-1:0] sum;
        sum = { LP_KSUM_W { 1'b0 } };
        for ( integer g = 0; g < LP_N_QUAD; g = g + 1 ) begin
            sum = sum + LP_KSUM_W'($signed(r2_quad[g*LP_KQUAD_W +: LP_KQUAD_W]));
        end
        r3_valid    <= r2_valid;
        r3_tok      <= r2_tok;
        r3_blk      <= r2_blk;
        r3_mode_v   <= r2_mode_v;
        r3_shift    <= r2_shift;
        r3_sum      <= sum;
        r3_prod     <= r2_aligned;
        r3_overflow <= r2_overflow;
    end
end

/***********************************************************/
/* STAGE 3b: K shift of the sum to the grid / V register   */
/***********************************************************/
/* Left: the signed sum shifted, exact. Right: arithmetic shift (floor), plus
   one when the sum is negative and a nonzero bit was shifted out, which is
   truncation toward zero.                                                   */
always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        out_valid_o  <= 1'b0;
        out_tok_o    <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        out_blk_o    <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        out_mode_v_o <= 1'b0;
        partial_o    <= { P_NMP_ACC_W { 1'b0 } };
        prod_o       <= { LP_LANES*P_NMP_ACC_W { 1'b0 } };
        overflow_o   <= 1'b0;
    end
    else begin
        logic [LP_SHIFT_W-1:0]                sh_mag;
        logic signed [P_NMP_ACC_W+LP_KSUM_W-1:0] wide;                 /* room for the left shift */
        logic signed [LP_KSUM_W-1:0]          floor_v;
        logic [LP_KSUM_W-1:0]                 lost;
        logic                                 corr;               /* truncation toward zero */
        logic signed [P_NMP_ACC_W-1:0]        val;
        logic                                 ovf;
        if ( r3_shift >= 0 ) begin
            sh_mag = r3_shift;
            if ( sh_mag >= LP_SHIFT_W'(P_NMP_ACC_W) ) begin
                val = { P_NMP_ACC_W { 1'b0 } };
                ovf = ( r3_sum != { LP_KSUM_W { 1'b0 } } );
            end
            else begin
                wide = (P_NMP_ACC_W+LP_KSUM_W)'(r3_sum) <<< sh_mag;
                val  = wide[P_NMP_ACC_W-1:0];
                ovf  = ( wide[P_NMP_ACC_W+LP_KSUM_W-1:P_NMP_ACC_W-1] != { (LP_KSUM_W+1) { wide[P_NMP_ACC_W-1] } } );
            end
        end
        else begin
            sh_mag  = -r3_shift;
            floor_v = r3_sum >>> sh_mag;
            lost    = ( sh_mag >= LP_SHIFT_W'(LP_KSUM_W) ) ? r3_sum : ( r3_sum & ~( { LP_KSUM_W { 1'b1 } } << sh_mag ) );
            corr    = r3_sum[LP_KSUM_W-1] && ( lost != { LP_KSUM_W { 1'b0 } } );
            val     = P_NMP_ACC_W'(floor_v) + { { (P_NMP_ACC_W-1) { 1'b0 } }, corr };
            ovf     = 1'b0;
        end
        out_valid_o  <= r3_valid;
        out_tok_o    <= r3_tok;
        out_blk_o    <= r3_blk;
        out_mode_v_o <= r3_mode_v;
        partial_o    <= val;
        prod_o       <= r3_prod;
        if ( r3_overflow || ( r3_valid && !r3_mode_v && ovf ) ) begin
            overflow_o <= 1'b1;                                          /* sticky */
        end
    end
end

endmodule
