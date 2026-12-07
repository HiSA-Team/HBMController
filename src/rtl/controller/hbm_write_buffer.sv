`timescale 1ps/1ps

// Simple dual-port (1W1R) write payload buffer targeting distributed LUTRAM.
// Tracks per-slot initialization in a small resettable bit-vector so reads of
// unwritten slots after reset return all-ones without adding a reset port to
// the data memory array.
module hbm_write_buffer #(
    parameter integer WIDTH = 256,
    parameter integer DEPTH = 4,
    localparam integer ADDR_WIDTH = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  logic                  clock_i,
    input  logic                  reset_ni,
    input  logic                  wr_en_i,
    input  logic [ADDR_WIDTH-1:0] wr_addr_i,
    input  logic [WIDTH-1:0]      wr_data_i,
    input  logic [ADDR_WIDTH-1:0] rd_addr_i,
    output logic [WIDTH-1:0]      rd_data_o
);
    (* ram_style = "distributed" *) logic [WIDTH-1:0] payload [0:DEPTH-1];
    logic [DEPTH-1:0] initialized_q;

    always_ff @(posedge clock_i) begin
        if (wr_en_i) begin
            payload[wr_addr_i] <= wr_data_i;
        end
    end

    always_ff @(posedge clock_i or negedge reset_ni) begin
        if (!reset_ni) begin
            initialized_q <= '0;
        end else if (wr_en_i) begin
            initialized_q[wr_addr_i] <= 1'b1;
        end
    end

    assign rd_data_o = initialized_q[rd_addr_i] ? payload[rd_addr_i] : {WIDTH{1'b1}};
endmodule
