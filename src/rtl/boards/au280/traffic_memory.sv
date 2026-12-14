`timescale 1ps/1ps

`include "hbm_controller.svh"

/******************************************************************************/
/* TRAFFIC MEMORY - request and result RAMs of the two traffic generators     */
/*                                                                            */
/* The host side is the BRAM port of a 64-bit AXI BRAM controller. The other  */
/* side is the RAM ports of one traffic_generator per lane, on their clock.   */
/* The two sides share nothing but the RAMs, which are the clock domain       */
/* crossing: the host must not touch them while a run is in progress.         */
/*                                                                            */
/* Host address map, 64-bit words, entry N of a region at N * 64 bytes        */
/* (offsets for P_INDEX_WIDTH = 11):                                          */
/*   0x00000  requests, lane PS0     words 0-3: write_data[255:0]             */
/*   0x20000  requests, lane PS1     word  4  : { read, address[31:0] }       */
/*   0x40000  results,  lane PS0     words 0-3: read data[255:0]              */
/*   0x60000  results,  lane PS1                                              */
/* The other words are not implemented and read as zero.                      */
/******************************************************************************/

module traffic_memory #(
    parameter P_INDEX_WIDTH = 11    /* entries per region: 2**P_INDEX_WIDTH */
)(
    /* Host side */
    input  logic                        host_clk_i,
    input  logic                        host_en_i,
    input  logic [7:0]                  host_we_i,
    input  logic [P_INDEX_WIDTH+7:0]    host_addr_i,        /* byte address */
    input  logic [63:0]                 host_wrdata_i,
    output logic [63:0]                 host_rddata_o,

    /* Generator side, index 0 = lane PS0, 1 = lane PS1 */
    input  logic                        clock_i,
    input  logic [P_INDEX_WIDTH-1:0]    req_ram_addr_i [2],
    output logic [P_DATA_WIDTH+32:0]    req_ram_data_o [2],
    input  logic                        res_ram_we_i   [2],
    input  logic [P_INDEX_WIDTH-1:0]    res_ram_addr_i [2],
    input  logic [P_DATA_WIDTH-1:0]     res_ram_data_i [2]
);

localparam LP_DATA_WORDS = P_DATA_WIDTH / 64;
localparam LP_REQ_WORDS  = LP_DATA_WORDS + 1;

logic [1:0]                 host_region;        /* { result, lane } */
logic [P_INDEX_WIDTH-1:0]   host_index;
logic [2:0]                 host_word;
logic [1:0]                 r_host_region;
logic [2:0]                 r_host_word;
logic [63:0]                host_rddata [4][8];

assign host_region = host_addr_i[P_INDEX_WIDTH+7:P_INDEX_WIDTH+6];
assign host_index  = host_addr_i[P_INDEX_WIDTH+5:6];
assign host_word   = host_addr_i[5:3];

always @ ( posedge host_clk_i ) begin
    if ( host_en_i ) begin
        r_host_region <= host_region;
        r_host_word   <= host_word;
    end
end

assign host_rddata_o = host_rddata[r_host_region][r_host_word];

genvar p, w;
generate
    for ( p = 0; p < 2; p = p + 1 ) begin : g_lane
        logic [64*LP_REQ_WORDS-1:0] req_entry;

        assign req_ram_data_o[p] = req_entry[P_DATA_WIDTH+32:0];

        for ( w = 0; w < 8; w = w + 1 ) begin : g_word

            if ( w < LP_REQ_WORDS ) begin : g_req
                dual_clock_ram #(
                    .DATA_WIDTH ( 64            ),
                    .ADDR_WIDTH ( P_INDEX_WIDTH )
                ) req_ram_u (
                    .clk_a      ( host_clk_i                                                 ),
                    .en_a       ( host_en_i                                                  ),
                    .wr_en_a    ( ( host_region == p && host_word == w ) ? host_we_i : 8'h00 ),
                    .addr_a     ( host_index                                                 ),
                    .data_in_a  ( host_wrdata_i                                              ),
                    .data_out_a ( host_rddata[p][w]                                          ),
                    .clk_b      ( clock_i                                                    ),
                    .wr_en_b    ( 1'b0                                                       ),
                    .addr_b     ( req_ram_addr_i[p]                                          ),
                    .data_in_b  ( 64'd0                                                      ),
                    .data_out_b ( req_entry[64*w +: 64]                                      )
                );
            end
            else begin : g_no_req
                assign host_rddata[p][w] = 64'd0;
            end

            if ( w < LP_DATA_WORDS ) begin : g_res
                dual_clock_ram #(
                    .DATA_WIDTH ( 64            ),
                    .ADDR_WIDTH ( P_INDEX_WIDTH )
                ) res_ram_u (
                    .clk_a      ( host_clk_i                                                     ),
                    .en_a       ( host_en_i                                                      ),
                    .wr_en_a    ( ( host_region == 2 + p && host_word == w ) ? host_we_i : 8'h00 ),
                    .addr_a     ( host_index                                                     ),
                    .data_in_a  ( host_wrdata_i                                                  ),
                    .data_out_a ( host_rddata[2+p][w]                                            ),
                    .clk_b      ( clock_i                                                        ),
                    .wr_en_b    ( res_ram_we_i[p]                                                ),
                    .addr_b     ( res_ram_addr_i[p]                                              ),
                    .data_in_b  ( res_ram_data_i[p][64*w +: 64]                                  ),
                    .data_out_b (                                                                )
                );
            end
            else begin : g_no_res
                assign host_rddata[2+p][w] = 64'd0;
            end
        end
    end
endgenerate

endmodule
