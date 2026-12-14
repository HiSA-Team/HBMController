`timescale 1ps/1ps

`include "hbm_controller.svh"

/******************************************************************************/
/* TESTBENCH FOR traffic_memory                                               */
/*                                                                            */
/* Same trace as traffic_generator_tb, with the RAMs of traffic_memory. The   */
/* testbench plays the host on a 250 MHz clock: it writes the requests        */
/* through the host port, starts the two generators, then reads the results   */
/* back through the host port.                                                */
/*                                                                            */
/* PASS: every result read by the host equals the data written.               */
/******************************************************************************/

module traffic_memory_tb;

localparam int P_INDEX_WIDTH = 11;
localparam int N_WR          = 1000;
localparam int N_REQ         = 2 * N_WR;
localparam int TIMEOUT       = 200000;      /* cycles */
localparam int LP_DATA_WORDS = P_DATA_WIDTH / 64;

logic clk      = 1'b0;
logic host_clk = 1'b0;
logic rst_n    = 1'b0;
logic start    = 1'b0;

always #1111 clk      = ~clk;               /* 450 MHz */
always #2000 host_clk = ~host_clk;          /* 250 MHz */

logic                        host_en     = 1'b0;
logic [7:0]                  host_we     = 8'h00;
logic [P_INDEX_WIDTH+7:0]    host_addr   = '0;
logic [63:0]                 host_wrdata = '0;
logic [63:0]                 host_rddata;

logic [P_DATA_WIDTH-1:0]     wr_data          [2][0:N_WR-1];

logic                        done             [2];
logic [P_INDEX_WIDTH:0]      rd_returned_cnt  [2];
logic [31:0]                 cycles           [2];
logic [P_INDEX_WIDTH-1:0]    req_ram_addr     [2];
logic [P_DATA_WIDTH+32:0]    req_ram_data     [2];
logic                        res_ram_we       [2];
logic [P_INDEX_WIDTH-1:0]    res_ram_addr     [2];
logic [P_DATA_WIDTH-1:0]     res_ram_data     [2];

logic [31:0]                 req_address      [2];
logic [P_REQ_WIDTH-1:0]      req_request      [2];
logic [P_DATA_WIDTH-1:0]     req_write_data   [2];
logic [P_REQ_ID_WIDTH-1:0]   req_id           [2];
logic                        req_valid        [2];
logic                        req_ready        [2];
logic                        rd_data_valid    [2];
logic [P_REQ_ID_WIDTH-1:0]   rd_data_req_id   [2];
logic [P_DATA_WIDTH-1:0]     rd_data          [2];

function automatic logic [31:0] f_addr ( input int ps, input int k );
    logic [31:0] a;
    a        = '0;
    a[2]     = ps[0];
    a[6:3]   = k[3:0];
    a[17:15] = k[11:9];
    a[14:10] = k[8:4];
    return a;
endfunction

/* Host accesses: one 64-bit word, as the AXI BRAM controller does them */
task automatic host_write ( input int region, input int index, input int word, input logic [63:0] data, input logic [7:0] strb );
    @ ( negedge host_clk );
    host_en     = 1'b1;
    host_we     = strb;
    host_addr   = { region[1:0], index[P_INDEX_WIDTH-1:0], word[2:0], 3'b000 };
    host_wrdata = data;
    @ ( negedge host_clk );
    host_en     = 1'b0;
    host_we     = 8'h00;
endtask

task automatic host_read ( input int region, input int index, input int word, output logic [63:0] data );
    @ ( negedge host_clk );
    host_en     = 1'b1;
    host_we     = 8'h00;
    host_addr   = { region[1:0], index[P_INDEX_WIDTH-1:0], word[2:0], 3'b000 };
    @ ( negedge host_clk );
    host_en     = 1'b0;
    data        = host_rddata;
endtask

traffic_memory #(
    .P_INDEX_WIDTH      ( P_INDEX_WIDTH )
) traffic_memory_u (
    .host_clk_i         ( host_clk      ),
    .host_en_i          ( host_en       ),
    .host_we_i          ( host_we       ),
    .host_addr_i        ( host_addr     ),
    .host_wrdata_i      ( host_wrdata   ),
    .host_rddata_o      ( host_rddata   ),
    .clock_i            ( clk           ),
    .req_ram_addr_i     ( req_ram_addr  ),
    .req_ram_data_o     ( req_ram_data  ),
    .res_ram_we_i       ( res_ram_we    ),
    .res_ram_addr_i     ( res_ram_addr  ),
    .res_ram_data_i     ( res_ram_data  )
);

genvar gp;
generate
    for ( gp = 0; gp < 2; gp++ ) begin : g_lane
        traffic_generator #(
            .P_INDEX_WIDTH      ( P_INDEX_WIDTH ),
            .P_RAM_LATENCY      ( 2             )
        ) traffic_generator_u (
            .clock_i            ( clk                           ),
            .reset_ni           ( rst_n                         ),
            .start_i            ( start                         ),
            .n_requests_i       ( (P_INDEX_WIDTH+1)'(N_REQ)     ),
            .done_o             ( done[gp]                      ),
            .rd_returned_cnt_o  ( rd_returned_cnt[gp]           ),
            .cycles_o           ( cycles[gp]                    ),
            .req_ram_addr_o     ( req_ram_addr[gp]              ),
            .req_ram_data_i     ( req_ram_data[gp]              ),
            .res_ram_we_o       ( res_ram_we[gp]                ),
            .res_ram_addr_o     ( res_ram_addr[gp]              ),
            .res_ram_data_o     ( res_ram_data[gp]              ),
            .req_address_o      ( req_address[gp]               ),
            .req_request_o      ( req_request[gp]               ),
            .req_write_data_o   ( req_write_data[gp]            ),
            .req_id_o           ( req_id[gp]                    ),
            .req_valid_o        ( req_valid[gp]                 ),
            .req_ready_i        ( req_ready[gp]                 ),
            .rd_data_valid_i    ( rd_data_valid[gp]             ),
            .rd_data_req_id_i   ( rd_data_req_id[gp]            ),
            .rd_data_i          ( rd_data[gp]                   )
        );
    end
endgenerate

hbm_channel_model hbm_channel_model_u (
    .clk                ( clk               ),
    .reset_ni           ( rst_n             ),
    .req_address_ps0    ( req_address[0]    ),
    .req_request_ps0    ( req_request[0]    ),
    .req_write_data_ps0 ( req_write_data[0] ),
    .req_id_ps0         ( req_id[0]         ),
    .req_valid_ps0      ( req_valid[0]      ),
    .req_ready_ps0      ( req_ready[0]      ),
    .req_address_ps1    ( req_address[1]    ),
    .req_request_ps1    ( req_request[1]    ),
    .req_write_data_ps1 ( req_write_data[1] ),
    .req_id_ps1         ( req_id[1]         ),
    .req_valid_ps1      ( req_valid[1]      ),
    .req_ready_ps1      ( req_ready[1]      ),
    .rd_data_valid_ps0  ( rd_data_valid[0]  ),
    .rd_data_req_id_ps0 ( rd_data_req_id[0] ),
    .rd_data_ps0        ( rd_data[0]        ),
    .rd_data_valid_ps1  ( rd_data_valid[1]  ),
    .rd_data_req_id_ps1 ( rd_data_req_id[1] ),
    .rd_data_ps1        ( rd_data[1]        )
);

int n_errors = 0;

initial begin
    int          cyc;
    int          r;
    logic [63:0] word;
    logic [63:0] expected;

    /* The host loads the trace: N_WR writes, then N_WR scrambled reads.
       Lane PS1 is loaded half a word at a time, to check the byte enables. */
    for ( int p = 0; p < 2; p++ ) begin
        for ( int k = 0; k < N_REQ; k++ ) begin
            r = ( k < N_WR ) ? k : ( ( k - N_WR ) * 7919 ) % N_WR;
            if ( k < N_WR ) begin
                for ( int w = 0; w < P_DATA_WIDTH/32; w++ ) begin
                    wr_data[p][k][32*w +: 32] = $urandom;
                end
            end
            for ( int w = 0; w <= LP_DATA_WORDS; w++ ) begin
                if ( w < LP_DATA_WORDS ) begin
                    word = ( k < N_WR ) ? wr_data[p][k][64*w +: 64] : 64'd0;
                end
                else begin
                    word = { 31'd0, ( k >= N_WR ), f_addr( p, r ) };
                end
                if ( p == 0 ) begin
                    host_write( p, k, w, word, 8'hff );
                end
                else begin
                    host_write( p, k, w, ~word, 8'hff );
                    host_write( p, k, w, word,  8'h0f );
                    host_write( p, k, w, word,  8'hf0 );
                end
            end
        end
    end

    repeat ( 20 ) @ ( negedge clk );
    rst_n = 1'b1;
    repeat ( 5 ) @ ( negedge clk );
    start = 1'b1;
    repeat ( 3 ) @ ( negedge clk );

    cyc = 0;
    while ( !( done[0] && done[1] ) && cyc < TIMEOUT ) begin
        @ ( negedge clk );
        cyc++;
    end
    start = 1'b0;

    if ( cyc == TIMEOUT ) begin
        $display("[ TB ]: ERROR timed out, done = %0b %0b", done[0], done[1]);
        n_errors++;
    end

    /* The host reads back the results, and one request region */
    for ( int p = 0; p < 2; p++ ) begin
        if ( rd_returned_cnt[p] != N_WR ) begin
            $display("[ TB ]: ERROR lane %0d returned %0d reads, expected %0d", p, rd_returned_cnt[p], N_WR);
            n_errors++;
        end
        for ( int k = N_WR; k < N_REQ; k++ ) begin
            r = ( ( k - N_WR ) * 7919 ) % N_WR;
            for ( int w = 0; w < 8; w++ ) begin
                expected = ( w < LP_DATA_WORDS ) ? wr_data[p][r][64*w +: 64] : 64'd0;
                host_read( 2 + p, k, w, word );
                if ( word !== expected ) begin
                    if ( n_errors < 8 ) begin
                        $display("[ TB ]: ERROR lane %0d result %0d word %0d = %h, expected %h", p, k, w, word, expected);
                    end
                    n_errors++;
                end
            end
        end
        for ( int k = 0; k < N_WR; k++ ) begin
            for ( int w = 0; w < 8; w++ ) begin
                expected = ( w < LP_DATA_WORDS )  ? wr_data[p][k][64*w +: 64] :
                           ( w == LP_DATA_WORDS ) ? { 32'd0, f_addr( p, k ) } : 64'd0;
                host_read( p, k, w, word );
                if ( word !== expected ) begin
                    if ( n_errors < 8 ) begin
                        $display("[ TB ]: ERROR lane %0d request %0d word %0d = %h, expected %h", p, k, w, word, expected);
                    end
                    n_errors++;
                end
            end
        end
        $display("[ TB ]: lane %0d: %0d requests in %0d cycles", p, N_REQ, cycles[p]);
    end

    if ( n_errors == 0 ) begin
        $display("[ TB ]: PASS");
    end
    else begin
        $display("[ TB ]: FAIL, %0d errors", n_errors);
    end
    $finish;
end

endmodule
