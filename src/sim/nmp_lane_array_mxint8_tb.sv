`timescale 1ps/1ps
/******************************************************************************/
/* Unit test of the MXINT8 lane array: nmp_lane_array_mxint8_preshift by      */
/* default, nmp_lane_array_mxint8 with the define NMP_MX_V_POSTSHIFT (vectors */
/* then with --v-postshift).                                                  */
/* Stimulus and expected outputs from utils/nmp_gen_lane_mxint8_vectors.py   */
/* (files nmp_lane8_stim.hex and nmp_lane8_exp.hex in the working directory). */
/* Compile with the define NMP_DTYPE_MXINT8. Checks, for every valid beat:    */
/* latency of 5 cycles, token / block / mode tags, the K partial or the 32 V  */
/* products bit for bit; then that overflow_o stays low on in-range data and  */
/* rises on a beat whose K partial cannot fit in the grid.                    */
/******************************************************************************/
`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

module nmp_lane_array_mxint8_tb;
localparam int N = 4000;
logic clk = 1'b0, rst_n = 1'b0;
always #5 clk = ~clk;

logic [255:0]  stim [0:9*N-1];
logic [2047:0] expm [0:5*N-1];

logic                                       beat_valid, mode_v;
logic [P_DATA_WIDTH-1:0]                    beat_data, q_chunk;
logic [P_NMP_MX_SCALE_W-1:0]                beat_scale, q_scale;
logic [P_NMP_SEQ_WIDTH-1:0]                 tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]             blk;
logic [P_NMP_P_FIXED_W-1:0]                 p_fixed;
logic                                       out_valid, out_mode_v, overflow;
logic [P_NMP_SEQ_WIDTH-1:0]                 out_tok;
logic [P_NMP_BLK_IDX_WIDTH-1:0]             out_blk;
logic signed [P_NMP_ACC_W-1:0]              partial;
logic [P_NMP_ELEM_PER_BEAT*P_NMP_ACC_W-1:0] prod;

`NMP_MX_LANE_ARRAY dut (
    .clock_i(clk), .reset_ni(rst_n),
    .beat_valid_i(beat_valid), .beat_data_i(beat_data), .beat_scale_i(beat_scale),
    .beat_tok_i(tok), .beat_blk_i(blk), .mode_v_i(mode_v),
    .q_chunk_i(q_chunk), .q_scale_i(q_scale), .p_fixed_i(p_fixed),
    .out_valid_o(out_valid), .out_tok_o(out_tok), .out_blk_o(out_blk), .out_mode_v_o(out_mode_v),
    .partial_o(partial), .prod_o(prod), .overflow_o(overflow));

integer cyc = 0, n_out = 0, n_in = 0, errors = 0;
integer in_cyc [0:N-1];

initial begin
    $readmemh("nmp_lane8_stim.hex", stim);
    $readmemh("nmp_lane8_exp.hex",  expm);
    beat_valid = 0; mode_v = 0; beat_data = 0; q_chunk = 0; beat_scale = 0; q_scale = 0; tok = 0; blk = 0; p_fixed = 0;
    repeat (3) @(negedge clk);
    rst_n = 1'b1;
    for (int k = 0; k < N; k++) begin
        @(negedge clk);
        beat_valid = stim[9*k][0];  mode_v = stim[9*k+1][0];
        beat_data  = stim[9*k+2];   q_chunk = stim[9*k+3];
        beat_scale = stim[9*k+4][7:0]; q_scale = stim[9*k+5][7:0];
        p_fixed    = stim[9*k+6][31:0]; tok = stim[9*k+7][P_NMP_SEQ_WIDTH-1:0]; blk = stim[9*k+8][P_NMP_BLK_IDX_WIDTH-1:0];
        if (beat_valid) begin in_cyc[n_in] = cyc; n_in++; end
    end
    @(negedge clk); beat_valid = 0;
    repeat (10) @(negedge clk);
    if (overflow !== 1'b0) begin $display("ERROR overflow raised on in-range data"); errors++; end
    /* one beat that cannot fit: K mode, scales 254 + 254, 127 * 127 everywhere */
    beat_valid = 1; mode_v = 0; beat_data = {32{8'h7F}}; q_chunk = {32{8'h7F}}; beat_scale = 8'd254; q_scale = 8'd254;
    @(negedge clk); beat_valid = 0;
    repeat (8) @(negedge clk);
    if (overflow !== 1'b1) begin $display("ERROR overflow not raised"); errors++; end
    $display("[TB SUMMARY] beats in %0d out %0d, errors %0d, RESULT: %s", n_in, n_out, errors,
             (errors == 0 && n_out == n_in) ? "PASS" : "FAIL");
    $finish;
end

always @(negedge clk) begin
    cyc <= cyc + 1;
    if (rst_n && out_valid && n_out < n_in) begin
        logic         emode;
        logic [15:0]  etok;
        logic [1:0]   eblk;
        logic [63:0]  ek;
        emode = expm[5*n_out][0]; etok = expm[5*n_out+1][15:0]; eblk = expm[5*n_out+2][1:0];
        ek    = expm[5*n_out+3][63:0];
        if (cyc - in_cyc[n_out] != 5) begin
            if (errors < 5) $display("ERROR latency %0d at beat %0d", cyc - in_cyc[n_out], n_out); errors++;
        end
        if (out_mode_v !== emode || out_tok !== etok || out_blk !== eblk) begin
            if (errors < 5) $display("ERROR tags at beat %0d", n_out); errors++;
        end
        if (!emode && partial !== ek) begin
            if (errors < 5) $display("ERROR K beat %0d: got %h exp %h", n_out, partial, ek); errors++;
        end
        if (emode && prod !== expm[5*n_out+4]) begin
            if (errors < 5) $display("ERROR V beat %0d", n_out); errors++;
        end
        n_out <= n_out + 1;
    end
end
endmodule
