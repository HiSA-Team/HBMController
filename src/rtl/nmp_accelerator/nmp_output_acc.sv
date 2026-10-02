`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/********************************************************************************/
/* NMP OUTPUT ACCUMULATORS (V pass)                                             */
/*                                                                              */
/* 128 fixed-point accumulators, one per element of the head output:            */
/*   o_acc[16j + i] += p_t * v_t[16j + i]   for every beat (t, j) of the pass   */
/* The accumulators are stored as 8 groups of 16 (one group per block index j,  */
/* 1024 bits each). A beat updates the 16 accumulators of its group. Integer    */
/* sums: any order of arrival gives the same result.                            */
/*                                                                              */
/* Two input ports, one per PS. PS0 delivers even blocks and PS1 odd blocks     */
/* (the region base is even), so the two ports work on disjoint groups.         */
/*                                                                              */
/* Each port is a three-stage read-modify-write pipeline:                       */
/*   read_group    reads the group of the beat from r_acc and registers it      */
/*                 with the products and the group index;                       */
/*   modify_group  adds the 16 products to the group;                           */
/*   write_group   writes the result back into r_acc at the registered index.   */
/* The read of a beat does not see the two writes still in flight on its port   */
/* (the one in write_group and the one written one cycle earlier): if the group */
/* matches, modify_group starts from that value instead of the one read.        */
/*                                                                              */
/* The read port serves the output stream. It is used only after the V pass     */
/* has drained, so it reads r_acc directly and is independent of the pipeline:  */
/* one cycle of latency, rd_acc_o holds the word asked for by rd_idx_i in the   */
/* previous cycle.                                                              */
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

/* Accumulators: element k of the head output is in group k[6:4], at offset k[3:0] */
logic [LP_GROUP_W-1:0]             r_acc [P_NMP_BLK_PER_ROW];

/* Pipeline registers, port 0 */
logic                              valid0_r0;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk0_r0;
logic [LP_GROUP_W-1:0]             prod0_r0;
logic [LP_GROUP_W-1:0]             group0_r0;                    /* group as read from r_acc              */

logic                              valid0_r1;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk0_r1;
logic [LP_GROUP_W-1:0]             group0_r1;                    /* accumulated group, to be written      */

logic                              valid0_r2;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk0_r2;
logic [LP_GROUP_W-1:0]             group0_r2;                    /* group written one cycle ago           */

/* Pipeline registers, port 1 */
logic                              valid1_r0;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk1_r0;
logic [LP_GROUP_W-1:0]             prod1_r0;
logic [LP_GROUP_W-1:0]             group1_r0;

logic                              valid1_r1;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk1_r1;
logic [LP_GROUP_W-1:0]             group1_r1;

logic                              valid1_r2;
logic [P_NMP_BLK_IDX_WIDTH-1:0]    blk1_r2;
logic [LP_GROUP_W-1:0]             group1_r2;

/* Group the op in modify_group adds its products to */
logic [LP_GROUP_W-1:0]             base0;
logic [LP_GROUP_W-1:0]             base1;

/*****************/
/* GROUP UPDATE  */
/*****************/

always @( posedge clock_i or negedge reset_ni ) begin : read_group
    if ( reset_ni == 1'b0 ) begin
        valid0_r0 <= 1'b0;
        blk0_r0   <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        prod0_r0  <= { LP_GROUP_W { 1'b0 } };
        group0_r0 <= { LP_GROUP_W { 1'b0 } };

        valid1_r0 <= 1'b0;
        blk1_r0   <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        prod1_r0  <= { LP_GROUP_W { 1'b0 } };
        group1_r0 <= { LP_GROUP_W { 1'b0 } };
    end
    else begin
        if ( in0_valid_i ) begin
            blk0_r0   <= in0_blk_i;
            prod0_r0  <= in0_prod_i;
            group0_r0 <= r_acc[in0_blk_i];
        end
        if ( in1_valid_i ) begin
            blk1_r0   <= in1_blk_i;
            prod1_r0  <= in1_prod_i;
            group1_r0 <= r_acc[in1_blk_i];
        end

        valid0_r0 <= in0_valid_i;
        valid1_r0 <= in1_valid_i;
    end
end


/* Forwarding. The read in read_group does not see the two most recent writes of
   its port: the group now in write_group (_r1, written at the end of this cycle)
   and the group written one cycle ago (_r2, written on the same edge that
   registered this read). If the group index matches, start from that value;
   _r1 is more recent than _r2 and already contains it, so it wins. The two
   ports work on disjoint groups, so each port only checks its own writes. */
assign base0 = ( valid0_r1 && ( blk0_r0 == blk0_r1 ) ) ? group0_r1 :
               ( valid0_r2 && ( blk0_r0 == blk0_r2 ) ) ? group0_r2 :
                                                         group0_r0;

assign base1 = ( valid1_r1 && ( blk1_r0 == blk1_r1 ) ) ? group1_r1 :
               ( valid1_r2 && ( blk1_r0 == blk1_r2 ) ) ? group1_r2 :
                                                         group1_r0;

always @( posedge clock_i or negedge reset_ni ) begin : modify_group
    if ( reset_ni == 1'b0 ) begin
        valid0_r1 <= 1'b0;
        blk0_r1   <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        group0_r1 <= { LP_GROUP_W { 1'b0 } };

        valid1_r1 <= 1'b0;
        blk1_r1   <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        group1_r1 <= { LP_GROUP_W { 1'b0 } };
    end
    else begin
        if ( valid0_r0 ) begin
            for ( integer i = 0; i < P_NMP_ELEM_PER_BEAT; i = i + 1 ) begin
                group0_r1[i*P_NMP_ACC_W +: P_NMP_ACC_W] <= $signed(base0[i*P_NMP_ACC_W +: P_NMP_ACC_W]) + $signed(prod0_r0[i*P_NMP_ACC_W +: P_NMP_ACC_W]);
            end
            blk0_r1 <= blk0_r0;
        end
        if ( valid1_r0 ) begin
            for ( integer i = 0; i < P_NMP_ELEM_PER_BEAT; i = i + 1 ) begin
                group1_r1[i*P_NMP_ACC_W +: P_NMP_ACC_W] <= $signed(base1[i*P_NMP_ACC_W +: P_NMP_ACC_W]) + $signed(prod1_r0[i*P_NMP_ACC_W +: P_NMP_ACC_W]);
            end
            blk1_r1 <= blk1_r0;
        end

        valid0_r1 <= valid0_r0;
        valid1_r1 <= valid1_r0;
    end
end


always @( posedge clock_i or negedge reset_ni ) begin : write_group
    if ( reset_ni == 1'b0 ) begin
        for ( integer g = 0; g < P_NMP_BLK_PER_ROW; g = g + 1 ) begin
            r_acc[g] <= { LP_GROUP_W { 1'b0 } };
        end

        valid0_r2 <= 1'b0;
        blk0_r2   <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        group0_r2 <= { LP_GROUP_W { 1'b0 } };

        valid1_r2 <= 1'b0;
        blk1_r2   <= { P_NMP_BLK_IDX_WIDTH { 1'b0 } };
        group1_r2 <= { LP_GROUP_W { 1'b0 } };
    end
    else begin
        if ( clear_i ) begin
            for ( integer g = 0; g < P_NMP_BLK_PER_ROW; g = g + 1 ) begin
                r_acc[g] <= { LP_GROUP_W { 1'b0 } };
            end
        end
        else begin
            if ( valid0_r1 ) begin
                r_acc[blk0_r1] <= group0_r1;
            end
            if ( valid1_r1 ) begin
                r_acc[blk1_r1] <= group1_r1;
            end
        end

        /* What is written this cycle is still invisible to the read of the op now
           in read_group: keep it one more cycle for the forwarding */
        valid0_r2 <= valid0_r1;
        blk0_r2   <= blk0_r1;
        group0_r2 <= group0_r1;

        valid1_r2 <= valid1_r1;
        blk1_r2   <= blk1_r1;
        group1_r2 <= group1_r1;
    end
end


/*****************/
/* READ PORT     */
/*****************/
/* Element rd_idx_i: offset rd_idx_i[3:0] inside group rd_idx_i[6:4]. A 16:1
   select inside every group, then an 8:1 select across the groups.           */
logic [P_NMP_BLK_IDX_WIDTH-1:0]    rd_bank;
logic [LP_ELEM_IDX_W-1:0]          rd_elem;
logic [P_NMP_ACC_W-1:0]            bank_word [P_NMP_BLK_PER_ROW];

assign rd_bank = rd_idx_i[P_NMP_OUT_IDX_WIDTH-1 : LP_ELEM_IDX_W];
assign rd_elem = rd_idx_i[LP_ELEM_IDX_W-1 : 0];

always_comb begin
    for ( integer g = 0; g < P_NMP_BLK_PER_ROW; g = g + 1 ) begin
        bank_word[g] = r_acc[g][rd_elem*P_NMP_ACC_W +: P_NMP_ACC_W];
    end
end

always @( posedge clock_i or negedge reset_ni ) begin : read_port
    if ( reset_ni == 1'b0 ) begin
        rd_acc_o <= { P_NMP_ACC_W { 1'b0 } };
    end
    else begin
        rd_acc_o <= bank_word[rd_bank];
    end
end


`ifdef DEBUG
/* The forwarding only checks the writes of the same port, which is correct as
   long as the two ports never touch the same group: PS0 even, PS1 odd. */
always @ ( posedge clock_i ) begin
    if ( reset_ni == 1'b1 && in0_valid_i && in0_blk_i[0] != 1'b0 ) begin
        $display("[ NMP OACC ]: ERROR PS0 beat on odd group %0d at %0t", in0_blk_i, $time);
    end
    if ( reset_ni == 1'b1 && in1_valid_i && in1_blk_i[0] != 1'b1 ) begin
        $display("[ NMP OACC ]: ERROR PS1 beat on even group %0d at %0t", in1_blk_i, $time);
    end
end
`endif

endmodule
