`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/********************************************************************************/
/* NMP OUTPUT ACCUMULATORS (V pass)                                             */
/*                                                                              */
/* 128 fixed-point accumulators, one per element of the head output:            */
/*   o_acc[16j + i] += p_t * v_t[16j + i]   for every beat (t, j) of the pass   */
/* A beat updates the 16 accumulators of its group j. Two input ports, one      */
/* per PS: PS0 delivers even blocks and PS1 odd blocks (the region base is      */
/* even), so the two ports never write the same group in the same cycle.        */
/* Integer sums: any order of arrival gives the same result.                    */
/*                                                                              */
/* 2026-09-13, two changes, both for timing and area. They do not change what   */
/* the module computes, only when the read port answers.                        */
/*                                                                              */
/* 1. The accumulators are one register per group instead of one flat 8192-bit  */
/*    vector. With a flat vector the two variable-index read-modify-write ports */
/*    plus the variable-index read port made the tool build a full crossbar in  */
/*    LUTs: 51526 LUTs, 63 % of the whole engine. Per group, the write side is  */
/*    a 2:1 mux and a clock enable.                                             */
/*                                                                              */
/* 2. rd_acc_o is REGISTERED, so a read takes one cycle. It used to be a 128:1  */
/*    mux feeding the Q31.32 -> fp32 conversion in the same cycle, and that was */
/*    the critical path of the engine: 28 logic levels, 11 CARRY8 in series,    */
/*    4.82 ns at every clock target. The read port is only used in S_OUTPUT,    */
/*    one index per cycle, so the extra cycle costs one cycle per head and      */
/*    nothing in throughput.                                                    */
/*                                                                              */
/* The accumulate path is untouched: same operands, same adders, same order     */
/* independence.                                                                */
/********************************************************************************/

module nmp_output_acc (
    input  logic                              clock_i,
    input  logic                              reset_ni,

    input  logic                              clear_i,          /* start of the job                      */

    /* Port 0 (PS0) */
    input  logic                              in0_valid_i,
    input  logic [P_NMP_BLK_IDX_WIDTH-1:0]    in0_blk_i,
    input  logic [P_NMP_ELEM_PER_BEAT*P_NMP_ACC_W-1:0] in0_prod_i,

    /* Port 1 (PS1) */
    input  logic                              in1_valid_i,
    input  logic [P_NMP_BLK_IDX_WIDTH-1:0]    in1_blk_i,
    input  logic [P_NMP_ELEM_PER_BEAT*P_NMP_ACC_W-1:0] in1_prod_i,

    /* Read port (output stream). One cycle of latency: rd_acc_o holds the word
       asked for by rd_idx_i in the PREVIOUS cycle.                            */
    input  logic [P_NMP_OUT_IDX_WIDTH-1:0]    rd_idx_i,
    output logic signed [P_NMP_ACC_W-1:0]     rd_acc_o
);

localparam LP_GROUP_W    = P_NMP_ELEM_PER_BEAT * P_NMP_ACC_W;             /* 1024 bits per group of 16 */
localparam LP_ELEM_IDX_W = $clog2(P_NMP_ELEM_PER_BEAT);                   /* 4                         */

/* Element k of the head output lives in group k[6:4], at offset k[3:0] inside
   it: exactly the layout the flat vector had, just split across registers.
   P_NMP_OUT_IDX_WIDTH == P_NMP_BLK_IDX_WIDTH + LP_ELEM_IDX_W (7 == 3 + 4).  */
logic [LP_GROUP_W-1:0]             r_acc     [P_NMP_BLK_PER_ROW];
logic [P_NMP_ACC_W-1:0]            bank_word [P_NMP_BLK_PER_ROW];

logic [P_NMP_BLK_IDX_WIDTH-1:0]    rd_bank;
logic [LP_ELEM_IDX_W-1:0]          rd_elem;

assign rd_bank = rd_idx_i[P_NMP_OUT_IDX_WIDTH-1 : LP_ELEM_IDX_W];
assign rd_elem = rd_idx_i[LP_ELEM_IDX_W-1 : 0];

/* One 8:1 mux per port to fetch the group being updated, then the 16 adds.
   Shared across the groups on purpose: replicating the adders per group would
   turn 32 adders into 256.                                                   */
logic [LP_GROUP_W-1:0]             group0;
logic [LP_GROUP_W-1:0]             group1;
logic [LP_GROUP_W-1:0]             group0_next;
logic [LP_GROUP_W-1:0]             group1_next;

assign group0 = r_acc[in0_blk_i];
assign group1 = r_acc[in1_blk_i];

always_comb begin
    for ( integer i = 0; i < P_NMP_ELEM_PER_BEAT; i = i + 1 ) begin
        group0_next[i*P_NMP_ACC_W +: P_NMP_ACC_W] = $signed(group0[i*P_NMP_ACC_W +: P_NMP_ACC_W]) + $signed(in0_prod_i[i*P_NMP_ACC_W +: P_NMP_ACC_W]);
        group1_next[i*P_NMP_ACC_W +: P_NMP_ACC_W] = $signed(group1[i*P_NMP_ACC_W +: P_NMP_ACC_W]) + $signed(in1_prod_i[i*P_NMP_ACC_W +: P_NMP_ACC_W]);
    end
end

genvar g;
generate
    for ( g = 0; g < P_NMP_BLK_PER_ROW; g = g + 1 ) begin : g_group

        /* The two ports never target the same group, so the priority between
           them is never exercised in practice - the DEBUG check below fires if
           it ever is. Keeping it explicit makes the mux a plain 2:1.          */
        always @ ( posedge clock_i or negedge reset_ni ) begin
            if ( reset_ni == 1'b0 ) begin
                r_acc[g] <= { LP_GROUP_W { 1'b0 } };
            end
            else if ( clear_i ) begin
                r_acc[g] <= { LP_GROUP_W { 1'b0 } };
            end
            else if ( in0_valid_i && ( in0_blk_i == P_NMP_BLK_IDX_WIDTH'(g) ) ) begin
                r_acc[g] <= group0_next;
            end
            else if ( in1_valid_i && ( in1_blk_i == P_NMP_BLK_IDX_WIDTH'(g) ) ) begin
                r_acc[g] <= group1_next;
            end
        end

        /* One 16:1 per group here, one 8:1 below: the old 128:1 mux split into
           two shallow levels.                                                 */
        assign bank_word[g] = r_acc[g][rd_elem*P_NMP_ACC_W +: P_NMP_ACC_W];

    end
endgenerate

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        rd_acc_o <= { P_NMP_ACC_W { 1'b0 } };
    end
    else begin
        rd_acc_o <= bank_word[rd_bank];
    end
end

`ifdef DEBUG
always @ ( posedge clock_i ) begin
    if ( reset_ni == 1'b1 && in0_valid_i && in1_valid_i && in0_blk_i == in1_blk_i ) begin
        $display("[ NMP OACC ]: ERROR both ports write group %0d in the same cycle at %0t", in0_blk_i, $time);
    end
end
`endif

endmodule
