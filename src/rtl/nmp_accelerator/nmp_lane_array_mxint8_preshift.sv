`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/******************************************************************************/
/* NMP LANE ARRAY, MXINT8, p_t SHIFTED BEFORE THE PRODUCTS                    */
/* (32 lanes, one pseudo-channel; the default, see nmp_accelerator.svh)       */
/*                                                                            */
/* Same ports, latency and K mode as nmp_lane_array_mxint8. In V mode the     */
/* block scale is applied to p_t, once per beat, instead of to the 32         */
/* products: the 32 elements of a beat belong to the same token, so they      */
/* share p_t and the scale.                                                   */
/*   K mode : lane i multiplies q[32j+i] by k_t[32j+i] (int8 x int8); the 32  */
/*            products are summed as integers and the sum is placed on the    */
/*            fixed-point grid once, by the two block scales                  */
/*   V mode : p_t (Q1.31) is shifted by the block scale of v plus G guard     */
/*            bits (one shifter per array); lane i multiplies the shifted     */
/*            p_t by |v_t[32j+i]|, drops the G guard bits and applies the     */
/*            sign: the product of lane i on the grid                         */
/*                                                                            */
/* Arithmetic (all integer), G = P_NMP_MX_PSH_GUARD:                          */
/*   K: as nmp_lane_array_mxint8                                              */
/*   V: s = cv - 164 + FRAC is the shift of p_fixed * Pv to the grid;         */
/*      p_sh = p_fixed * 2^(s + G), truncated when s + G < 0;                 */
/*      lane value = sign(Pv) * floor(p_sh * |Pv| / 2^G).                     */
/*      For s >= -G this equals the shifted exact product (left exact, right  */
/*      truncated toward zero); for s < -G the bits of p_fixed below the      */
/*      guard bits are dropped before the product.                            */
/*   A value that does not fit in the 64-bit grid raises overflow_o (sticky). */
/*                                                                            */
/* Pipeline, 5 cycles from input to output:                                   */
/*   stage 0  input registers                                                 */
/*   stage 1  K: magnitude products          V: p_t shift (one per beat)      */
/*   stage 2  K: signed products, 8 sums of 4  V: products p_sh * |Pv|        */
/*   stage 3a K: sum of the 8                V: guard bits dropped, sign      */
/*   stage 3b K: shift of the sum to the grid  V: register                    */
/******************************************************************************/

module nmp_lane_array_mxint8_preshift (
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
localparam int LP_G        = P_NMP_MX_PSH_GUARD;                                      /* guard bits below the grid        */
localparam int LP_PSH_W    = P_NMP_ACC_W - 1 + LP_G;                                  /* 71: p_sh, below 2^(63+G) or overflow */
localparam int LP_VPROD_W  = LP_PSH_W + LP_MAG_W;                                     /* 79: p_sh * |Pv|                  */
localparam int LP_KMAG_W   = 2 * LP_MAG_W;                                            /* 16: |Pq| * |Pk|                  */
localparam int LP_KPROD_W  = LP_KMAG_W + 1;                                           /* 17: signed Pq * Pk               */
localparam int LP_KQUAD_W  = LP_KPROD_W + 2;                                          /* 19: sum of 4                     */
localparam int LP_KSUM_W   = LP_KPROD_W + 5;                                          /* 22: sum of 32                    */
localparam int LP_N_QUAD   = LP_LANES / 4;                                            /* 8                                */
localparam int LP_SHIFT_W  = 10;                                                      /* shift amount, signed             */

/* Shift to the grid: K  cq + ck - 2*(127 + 6) + FRAC
                      V  cv - (127 + 6) - 31 + FRAC, plus G for p_sh           */
localparam logic signed [LP_SHIFT_W-1:0] LP_K_OFFSET =
    LP_SHIFT_W'(P_NMP_ACC_FRAC - 2 * ( P_NMP_MX_SCALE_BIAS + P_NMP_MX_ELEM_FRAC ));
localparam logic signed [LP_SHIFT_W-1:0] LP_V_OFFSET =
    LP_SHIFT_W'(P_NMP_ACC_FRAC - P_NMP_MX_SCALE_BIAS - P_NMP_MX_ELEM_FRAC - P_NMP_P_FIXED_FRAC + LP_G);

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

/***************************************************************/
/* STAGE 1: K magnitude products / V p_t shifted once per beat */
/***************************************************************/
logic                                  r1_valid;
logic [P_NMP_SEQ_WIDTH-1:0]            r1_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]        r1_blk;
logic                                  r1_mode_v;
logic [LP_LANES*LP_KMAG_W-1:0]         r1_kmag;            /* K: |Pq * Pk| of lane i at [16i +: 16]   */
logic [LP_LANES*LP_MAG_W-1:0]          r1_vmag;            /* V: |Pv| of lane i at [8i +: 8]          */
logic [LP_LANES-1:0]                   r1_sign;
logic signed [LP_SHIFT_W-1:0]          r1_shift;           /* K: shift of the block sum to the grid   */
logic [LP_PSH_W-1:0]                   r1_psh;             /* V: p_t * 2^(s + G)                      */
logic                                  r1_psh_ovf;         /* V: p_t * 2^(s + G) does not fit         */

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r1_valid   <= 1'b0;
        r1_tok     <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r1_blk     <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r1_mode_v  <= 1'b0;
        r1_kmag    <= { LP_LANES*LP_KMAG_W { 1'b0 } };
        r1_vmag    <= { LP_LANES*LP_MAG_W { 1'b0 } };
        r1_sign    <= { LP_LANES { 1'b0 } };
        r1_shift   <= { LP_SHIFT_W { 1'b0 } };
        r1_psh     <= { LP_PSH_W { 1'b0 } };
        r1_psh_ovf <= 1'b0;
    end
    else begin
        logic [LP_MAG_W-1:0]                    qa;
        logic [LP_MAG_W-1:0]                    db;
        logic [LP_MAG_W-1:0]                    mag_q;
        logic [LP_MAG_W-1:0]                    mag_d;
        logic signed [LP_SHIFT_W-1:0]           sv;
        logic [LP_SHIFT_W-1:0]                  sh_mag;
        logic [LP_PSH_W+P_NMP_P_FIXED_W-1:0]    wide;             /* room for the left shift */
        r1_valid  <= r0_valid;
        r1_tok    <= r0_tok;
        r1_blk    <= r0_blk;
        r1_mode_v <= r0_mode_v;
        for ( integer i = 0; i < LP_LANES; i = i + 1 ) begin
            qa    = r0_q   [i*LP_MAG_W +: LP_MAG_W];
            db    = r0_beat[i*LP_MAG_W +: LP_MAG_W];
            mag_q = qa[LP_MAG_W-1] ? ( ~qa + 1'b1 ) : qa;             /* -128 -> 128 */
            mag_d = db[LP_MAG_W-1] ? ( ~db + 1'b1 ) : db;
            r1_kmag[i*LP_KMAG_W +: LP_KMAG_W] <= mag_q * mag_d;
            r1_vmag[i*LP_MAG_W  +: LP_MAG_W]  <= mag_d;
            r1_sign[i] <= r0_mode_v ? db[LP_MAG_W-1] : ( qa[LP_MAG_W-1] ^ db[LP_MAG_W-1] );  /* p_t is never negative */
        end
        r1_shift <= $signed({ 2'b00, r0_q_scale }) + $signed({ 2'b00, r0_scale }) + LP_K_OFFSET;

        /* p_sh: left exact (overflow when bits go past LP_PSH_W), right floor */
        sv = $signed({ 2'b00, r0_scale }) + LP_V_OFFSET;
        if ( sv >= 0 ) begin
            sh_mag = sv;
            if ( sh_mag >= LP_SHIFT_W'(LP_PSH_W) ) begin
                r1_psh     <= { LP_PSH_W { 1'b0 } };
                r1_psh_ovf <= ( r0_p != { P_NMP_P_FIXED_W { 1'b0 } } );
            end
            else begin
                wide       = { { LP_PSH_W { 1'b0 } }, r0_p } << sh_mag;
                r1_psh     <= wide[LP_PSH_W-1:0];
                r1_psh_ovf <= ( wide[LP_PSH_W+P_NMP_P_FIXED_W-1:LP_PSH_W] != { P_NMP_P_FIXED_W { 1'b0 } } );
            end
        end
        else begin
            sh_mag     = -sv;
            r1_psh     <= { { (LP_PSH_W-P_NMP_P_FIXED_W) { 1'b0 } }, r0_p } >> sh_mag;
            r1_psh_ovf <= 1'b0;
        end
    end
end

/******************************************************************/
/* STAGE 2: K signed products, 8 sums of 4 / V products           */
/******************************************************************/
logic                                          r2_valid;
logic [P_NMP_SEQ_WIDTH-1:0]                    r2_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]                r2_blk;
logic                                          r2_mode_v;
logic signed [LP_SHIFT_W-1:0]                  r2_shift;
logic [LP_N_QUAD*LP_KQUAD_W-1:0]               r2_quad;        /* K: signed sum of lanes 4g .. 4g+3   */
logic [LP_LANES*LP_VPROD_W-1:0]                r2_vprod;       /* V: p_sh * |Pv| of lane i            */
logic [LP_LANES-1:0]                           r2_sign;
logic [LP_LANES-1:0]                           r2_ovf;         /* V: p_sh overflow on a nonzero lane  */

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r2_valid  <= 1'b0;
        r2_tok    <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        r2_blk    <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        r2_mode_v <= 1'b0;
        r2_shift  <= { LP_SHIFT_W { 1'b0 } };
        r2_quad   <= { LP_N_QUAD*LP_KQUAD_W { 1'b0 } };
        r2_vprod  <= { LP_LANES*LP_VPROD_W { 1'b0 } };
        r2_sign   <= { LP_LANES { 1'b0 } };
        r2_ovf    <= { LP_LANES { 1'b0 } };
    end
    else begin
        logic signed [LP_KPROD_W-1:0]        kprod;
        logic signed [LP_KQUAD_W-1:0]        qsum;
        logic [LP_MAG_W-1:0]                 vmag;
        r2_valid  <= r1_valid;
        r2_tok    <= r1_tok;
        r2_blk    <= r1_blk;
        r2_mode_v <= r1_mode_v;
        r2_shift  <= r1_shift;
        r2_sign   <= r1_sign;

        /* K: signed products of the 32 lanes, summed by 4 */
        for ( integer g = 0; g < LP_N_QUAD; g = g + 1 ) begin
            qsum = { LP_KQUAD_W { 1'b0 } };
            for ( integer i = 4*g; i < 4*g + 4; i = i + 1 ) begin
                kprod = $signed({ 1'b0, r1_kmag[i*LP_KMAG_W +: LP_KMAG_W] });
                kprod = r1_sign[i] ? -kprod : kprod;
                qsum  = qsum + LP_KQUAD_W'(kprod);
            end
            r2_quad[g*LP_KQUAD_W +: LP_KQUAD_W] <= qsum;
        end

        /* V: the shifted p_t times every element of the beat */
        for ( integer i = 0; i < LP_LANES; i = i + 1 ) begin
            vmag = r1_vmag[i*LP_MAG_W +: LP_MAG_W];
            r2_vprod[i*LP_VPROD_W +: LP_VPROD_W] <= r1_psh * vmag;
            r2_ovf[i] <= r1_psh_ovf && ( vmag != { LP_MAG_W { 1'b0 } } );
        end
    end
end

/***********************************************************/
/* STAGE 3a: K sum of the 8 / V guard bits dropped, sign   */
/***********************************************************/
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
        logic signed [LP_KSUM_W-1:0]   sum;
        logic [LP_VPROD_W-1:0]         vp;
        logic [P_NMP_ACC_W-1:0]        mag;
        logic                          ovf;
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
        r3_overflow <= 1'b0;

        /* V: floor(p_sh * |Pv| / 2^G) must fit in 63 bits; then the sign */
        for ( integer i = 0; i < LP_LANES; i = i + 1 ) begin
            vp  = r2_vprod[i*LP_VPROD_W +: LP_VPROD_W];
            mag = { 1'b0, vp[LP_G +: P_NMP_ACC_W-1] };
            ovf = r2_ovf[i] || ( vp[LP_VPROD_W-1:LP_G+P_NMP_ACC_W-1] != { (LP_VPROD_W-LP_G-P_NMP_ACC_W+1) { 1'b0 } } );
            if ( r2_valid && r2_mode_v && ovf ) begin
                r3_overflow <= 1'b1;
            end
            r3_prod[i*P_NMP_ACC_W +: P_NMP_ACC_W] <= r2_sign[i] ? -mag : mag;
        end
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
