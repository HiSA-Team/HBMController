`timescale 1ps / 1ps

/* True dual port RAM, one clock per port.
   Port A: enable, byte write enables, read latency 1.
   Port B: whole word write, read latency 2.          */
module dual_clock_ram #(
    parameter DATA_WIDTH=64,
    parameter ADDR_WIDTH=11
)(
    input clk_a,
    input en_a,
    input [(DATA_WIDTH/8-1):0] wr_en_a,
    input [(ADDR_WIDTH-1):0] addr_a,
    input [(DATA_WIDTH-1):0] data_in_a,
    output [(DATA_WIDTH-1):0] data_out_a,

    input clk_b,
    input wr_en_b,
    input [(ADDR_WIDTH-1):0] addr_b,
    input [(DATA_WIDTH-1):0] data_in_b,
    output [(DATA_WIDTH-1):0] data_out_b
);

(* ram_style = "block" *) reg [DATA_WIDTH-1:0] ram[0:2**ADDR_WIDTH-1];
reg [DATA_WIDTH-1:0] data_out_a_reg;
reg [DATA_WIDTH-1:0] data_b_reg;
reg [DATA_WIDTH-1:0] data_out_b_reg;

integer i;

always @ (posedge clk_a) begin
    if (en_a) begin
        for (i = 0; i < DATA_WIDTH/8; i = i + 1) begin
            if (wr_en_a[i]) begin
                ram[addr_a][8*i +: 8] <= data_in_a[8*i +: 8];
            end
        end
        data_out_a_reg <= ram[addr_a];
    end
end

always @ (posedge clk_b) begin
    if (wr_en_b) begin
        ram[addr_b] <= data_in_b;
    end
    data_b_reg <= ram[addr_b];
    data_out_b_reg <= data_b_reg;
end

assign data_out_a = data_out_a_reg;
assign data_out_b = data_out_b_reg;

endmodule
