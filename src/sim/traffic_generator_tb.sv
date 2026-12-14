`timescale 1ps/1ps

`include "hbm_controller.svh"

/******************************************************************************/
/* TESTBENCH FOR traffic_generator                                            */
/*                                                                            */
/* Two generators, one per lane, against the behavioural channel model of     */
/* src/sim/verilator/HBM_controller_top_model.sv. Each lane writes N_WR       */
/* blocks and reads them back in a scrambled order, so the returns come out   */
/* of order. The run is repeated to check that start_i can be used again.     */
/*                                                                            */
/* PASS: every result equals the data written, and the reads in flight on a   */
/* lane never exceed P_RD_ID_BUFFER_LEN.                                      */
/******************************************************************************/

module traffic_generator_tb #(
    parameter int P_RAM_LATENCY = 2
);

localparam int P_INDEX_WIDTH = 11;
localparam int N_WR          = 1000;
localparam int N_REQ         = 2 * N_WR;
localparam int N_RUNS        = 2;
localparam int TIMEOUT       = 200000;      /* cycles */
localparam int LP_RAM_LEN    = 2**P_INDEX_WIDTH;

logic clk   = 1'b0;
logic rst_n = 1'b0;
logic start = 1'b0;

always #1111 clk = ~clk;                    /* 450 MHz */

logic [P_DATA_WIDTH+32:0]    req_ram          [2][0:LP_RAM_LEN-1];
logic [P_DATA_WIDTH+32:0]    req_ram_q        [2][P_RAM_LATENCY];
logic [P_DATA_WIDTH-1:0]     res_ram          [2][0:LP_RAM_LEN-1];
logic [P_DATA_WIDTH-1:0]     wr_data          [2][0:N_WR-1];
logic [P_DATA_WIDTH-1:0]     expected         [2][0:LP_RAM_LEN-1];

logic                        done             [2];
logic [P_INDEX_WIDTH:0]      rd_returned_cnt  [2];
logic [31:0]                 cycles           [2];
logic [P_INDEX_WIDTH-1:0]    req_ram_addr     [2];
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

/* Mapping policy 1: row a[28:15], column a[14:10], bank a[6:3], pseudo-channel a[2].
   32 blocks per row of a bank: the writes are mostly row hits, the scrambled
   reads a mix of hits and misses.                                            */
function automatic logic [31:0] f_addr ( input int ps, input int k );
    logic [31:0] a;
    a        = '0;
    a[2]     = ps[0];
    a[6:3]   = k[3:0];
    a[17:15] = k[11:9];
    a[14:10] = k[8:4];
    return a;
endfunction

genvar gp;
generate
    for ( gp = 0; gp < 2; gp++ ) begin : g_lane

        /* Request RAM with P_RAM_LATENCY cycles of read latency, result RAM */
        always @ ( posedge clk ) begin
            req_ram_q[gp][0] <= req_ram[gp][req_ram_addr[gp]];
            for ( int s = 1; s < P_RAM_LATENCY; s++ ) begin
                req_ram_q[gp][s] <= req_ram_q[gp][s-1];
            end

            if ( res_ram_we[gp] ) begin
                res_ram[gp][res_ram_addr[gp]] <= res_ram_data[gp];
            end
        end

        traffic_generator #(
            .P_INDEX_WIDTH      ( P_INDEX_WIDTH ),
            .P_RAM_LATENCY      ( P_RAM_LATENCY )
        ) traffic_generator_u (
            .clock_i            ( clk                                ),
            .reset_ni           ( rst_n                              ),
            .start_i            ( start                              ),
            .n_requests_i       ( (P_INDEX_WIDTH+1)'(N_REQ)          ),
            .done_o             ( done[gp]                           ),
            .rd_returned_cnt_o  ( rd_returned_cnt[gp]                ),
            .cycles_o           ( cycles[gp]                         ),
            .req_ram_addr_o     ( req_ram_addr[gp]                   ),
            .req_ram_data_i     ( req_ram_q[gp][P_RAM_LATENCY-1]     ),
            .res_ram_we_o       ( res_ram_we[gp]                     ),
            .res_ram_addr_o     ( res_ram_addr[gp]                   ),
            .res_ram_data_o     ( res_ram_data[gp]                   ),
            .req_address_o      ( req_address[gp]                    ),
            .req_request_o      ( req_request[gp]                    ),
            .req_write_data_o   ( req_write_data[gp]                 ),
            .req_id_o           ( req_id[gp]                         ),
            .req_valid_o        ( req_valid[gp]                      ),
            .req_ready_i        ( req_ready[gp]                      ),
            .rd_data_valid_i    ( rd_data_valid[gp]                  ),
            .rd_data_req_id_i   ( rd_data_req_id[gp]                 ),
            .rd_data_i          ( rd_data[gp]                        )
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
    int cyc;
    int r;

    /* Trace: N_WR writes, then N_WR reads of the same blocks, scrambled */
    for ( int p = 0; p < 2; p++ ) begin
        for ( int k = 0; k < N_WR; k++ ) begin
            for ( int w = 0; w < P_DATA_WIDTH/32; w++ ) begin
                wr_data[p][k][32*w +: 32] = $urandom;
            end
            req_ram[p][k] = { 1'b0, f_addr( p, k ), wr_data[p][k] };
        end
        for ( int k = 0; k < N_WR; k++ ) begin
            r = ( k * 7919 ) % N_WR;
            req_ram[p][N_WR+k]  = { 1'b1, f_addr( p, r ), { P_DATA_WIDTH { 1'b0 } } };
            expected[p][N_WR+k] = wr_data[p][r];
        end
    end

    repeat ( 20 ) @ ( negedge clk );
    rst_n = 1'b1;

    for ( int run = 0; run < N_RUNS; run++ ) begin
        for ( int p = 0; p < 2; p++ ) begin
            for ( int k = 0; k < LP_RAM_LEN; k++ ) begin
                res_ram[p][k] = 'x;
            end
        end

        repeat ( 5 ) @ ( negedge clk );
        start = 1'b1;
        repeat ( 3 ) @ ( negedge clk );

        cyc = 0;
        while ( !( done[0] && done[1] ) && cyc < TIMEOUT ) begin
            @ ( negedge clk );
            cyc++;
        end
        start = 1'b0;
        repeat ( 5 ) @ ( negedge clk );

        if ( cyc == TIMEOUT ) begin
            $display("[ TB ]: ERROR run %0d timed out, done = %0b %0b", run, done[0], done[1]);
            n_errors++;
        end

        for ( int p = 0; p < 2; p++ ) begin
            if ( rd_returned_cnt[p] != N_WR ) begin
                $display("[ TB ]: ERROR run %0d lane %0d returned %0d reads, expected %0d", run, p, rd_returned_cnt[p], N_WR);
                n_errors++;
            end
            for ( int k = N_WR; k < N_REQ; k++ ) begin
                if ( res_ram[p][k] !== expected[p][k] ) begin
                    if ( n_errors < 8 ) begin
                        $display("[ TB ]: ERROR run %0d lane %0d result %0d = %h, expected %h", run, p, k, res_ram[p][k], expected[p][k]);
                    end
                    n_errors++;
                end
            end
            $display("[ TB ]: run %0d lane %0d: %0d requests in %0d cycles, %.2f GB/s",
                     run, p, N_REQ, cycles[p], real'(N_REQ) * 32.0 / ( real'(cycles[p]) * 2.222 ));
        end
    end

    if ( hbm_channel_model_u.max_inflight_ps0 > P_RD_ID_BUFFER_LEN || hbm_channel_model_u.max_inflight_ps1 > P_RD_ID_BUFFER_LEN ) begin
        $display("[ TB ]: ERROR reads in flight %0d / %0d, limit %0d",
                 hbm_channel_model_u.max_inflight_ps0, hbm_channel_model_u.max_inflight_ps1, P_RD_ID_BUFFER_LEN);
        n_errors++;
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
