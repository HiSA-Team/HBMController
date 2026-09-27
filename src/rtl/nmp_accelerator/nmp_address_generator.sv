`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/******************************************************************************/
/* NMP ADDRESS GENERATOR                                                      */
/*                                                                            */
/* Walks a contiguous region of block indices [base, base + n_blk) and issues */
/* one read request per block on the request port of HBM_channel_controller.  */
/*                                                                            */
/* 2026-09-15, port v2: TWO LANES, one per pseudo-channel, same-cycle ready.  */
/*                                                                            */
/* Block b lives on pseudo-channel b[0] (f_nmp_blk_to_addr puts b[0] in the   */
/* PS bit of the address), so the region splits by parity: lane PS0 walks     */
/* base, base+2, base+4, ...  and lane PS1 walks base+1, base+3, ...  Each     */
/* lane has its own pointer, its own request bus and its own credit counter,  */
/* and the two advance independently: a lane whose bank is busy holds its     */
/* request while the other keeps going.                                       */
/*                                                                            */
/* Handshake, per lane: a request is taken on the edge that ends a cycle in   */
/* which valid and ready are both high. ready is combinational (the           */
/* controller answers in the same cycle), so a lane can present a new block   */
/* every cycle: up to two requests per cycle per channel, one per PS, which   */
/* is what the two pseudo-channels can carry.                                 */
/*                                                                            */
/* Request ids: the consumer places a returning beat by (id - base_id), so    */
/* block base + k must carry id base_id + k. Lane p therefore starts at       */
/* base_id + p and steps by two. base is even and n_blk is even (8 * S), so   */
/* lane PS0 ends exactly at base_id + n_blk, which is where the next job      */
/* starts: next_req_id_o is lane PS0's counter.                               */
/*                                                                            */
/* Flow control, per lane: issued - consumed <= P_NMP_INFLIGHT_PS_MAX, which  */
/* is P_RD_ID_BUFFER_LEN, the depth of the controller's read-id FIFO for that */
/* PS (it has no backpressure). credit_ps<p>_i is one beat consumed on that   */
/* PS this cycle.                                                             */
/******************************************************************************/

module nmp_address_generator (
    input  logic                              clock_i,
    input  logic                              reset_ni,

    /* Job */
    input  logic                              start_i,          /* one cycle pulse                       */
    input  logic [P_NMP_BLK_ADDR_WIDTH-1:0]   base_blk_i,       /* first block index of the region, EVEN */
    input  logic [P_NMP_BLK_ADDR_WIDTH-1:0]   n_blk_i,          /* number of blocks to read, EVEN        */
    output logic                              busy_o,           /* requests still to be issued           */
    output logic                              done_o,           /* one cycle pulse: last request accepted*/

    /* Flow control from the consumer, per pseudo-channel */
    input  logic                              credit_ps0_i,     /* a beat of PS0 consumed this cycle     */
    input  logic                              credit_ps1_i,     /* a beat of PS1 consumed this cycle     */
    output logic [P_NMP_INFLIGHT_WIDTH:0]     outstanding_o,    /* issued - consumed, both lanes         */
    output logic [P_REQ_ID_WIDTH-1:0]         next_req_id_o,    /* id the next job will start from       */

    /* HBM_channel_controller request port, lane PS0 */
    output logic [31:0]                       address_ps0_o,
    output logic [P_REQ_WIDTH-1:0]            request_ps0_o,
    output logic [P_REQ_ID_WIDTH-1:0]         request_id_ps0_o,
    output logic                              request_valid_ps0_o,
    input  logic                              request_ready_ps0_i,

    /* HBM_channel_controller request port, lane PS1 */
    output logic [31:0]                       address_ps1_o,
    output logic [P_REQ_WIDTH-1:0]            request_ps1_o,
    output logic [P_REQ_ID_WIDTH-1:0]         request_id_ps1_o,
    output logic                              request_valid_ps1_o,
    input  logic                              request_ready_ps1_i,

    /* Statistics (cycles) */
    output logic [31:0]                       stall_credit_cnt_o, /* cycles with a lane idle for lack of credit   */
    output logic [31:0]                       wait_picked_cnt_o   /* cycles with a request on a lane and no ready */
);

/* Per lane state. Index 0 = PS0, 1 = PS1. */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   r_blk        [2];   /* next block to present                  */
logic [P_NMP_BLK_ADDR_WIDTH-1:0]   r_remaining  [2];   /* blocks still to be presented           */
logic                              r_busy       [2];
logic                              r_valid      [2];
logic [31:0]                       r_address    [2];
logic [P_REQ_ID_WIDTH-1:0]         r_id         [2];
logic [P_NMP_INFLIGHT_PS_WIDTH:0]  r_outstanding[2];

logic                              accepted     [2];
logic                              ready        [2];
logic                              credit       [2];
logic [P_NMP_INFLIGHT_PS_WIDTH:0]  outstanding_next [2];
logic                              has_credit   [2];
logic                              lane_done    [2];   /* this edge ends the lane's job          */

logic                              r_done;

assign ready[0]  = request_ready_ps0_i;
assign ready[1]  = request_ready_ps1_i;
assign credit[0] = credit_ps0_i;
assign credit[1] = credit_ps1_i;

assign address_ps0_o        = r_address[0];
assign address_ps1_o        = r_address[1];
assign request_ps0_o        = P_RD_REQ;                                       /* v1: read only */
assign request_ps1_o        = P_RD_REQ;
assign request_id_ps0_o     = r_id[0];
assign request_id_ps1_o     = r_id[1];
assign request_valid_ps0_o  = r_valid[0];
assign request_valid_ps1_o  = r_valid[1];

assign busy_o        = r_busy[0] | r_busy[1];
assign done_o        = r_done;
assign next_req_id_o = r_id[0];
assign outstanding_o = { 1'b0, r_outstanding[0] } + { 1'b0, r_outstanding[1] };

genvar p;
generate
    for ( p = 0; p < 2; p = p + 1 ) begin : g_lane

        assign accepted[p] = r_valid[p] & ready[p];

        /* Value after this edge: the request accepted now is counted, the beat
           consumed now is not. Never below zero.                              */
        assign outstanding_next[p] = r_outstanding[p]
                                   + { { P_NMP_INFLIGHT_PS_WIDTH { 1'b0 } }, accepted[p] }
                                   - { { P_NMP_INFLIGHT_PS_WIDTH { 1'b0 } }, ( credit[p] & ( r_outstanding[p] != '0 ) ) };
        assign has_credit[p]       = ( outstanding_next[p] < P_NMP_INFLIGHT_PS_MAX[P_NMP_INFLIGHT_PS_WIDTH:0] );

        /* The lane's job ends on the edge where its last request is taken, or
           on the edge where it finds nothing left to present.                  */
        assign lane_done[p] = r_busy[p] & ( accepted[p] | ~r_valid[p] ) & ( r_remaining[p] == '0 );

        always @ ( posedge clock_i or negedge reset_ni ) begin
            if ( reset_ni == 1'b0 ) begin
                r_outstanding[p] <= '0;
            end
            else begin
                r_outstanding[p] <= outstanding_next[p];
            end
        end

        always @ ( posedge clock_i or negedge reset_ni ) begin
            if ( reset_ni == 1'b0 ) begin
                r_blk[p]       <= '0;
                r_remaining[p] <= '0;
                r_busy[p]      <= 1'b0;
                r_valid[p]     <= 1'b0;
                r_address[p]   <= 32'd0;
                r_id[p]        <= { P_REQ_ID_WIDTH { 1'b0 } };
            end
            else begin
                if ( start_i && ~r_busy[0] && ~r_busy[1] ) begin
                    /* Latch the job: lane p takes the blocks of its parity.
                       Lane PS1's id is lane PS0's plus one: PS0 has already
                       ended at the base of this job.                            */
                    r_blk[p]       <= base_blk_i + p;
                    r_remaining[p] <= n_blk_i >> 1;
                    r_busy[p]      <= ( ( n_blk_i >> 1 ) != '0 );
                    r_valid[p]     <= 1'b0;
                    if ( p == 1 ) begin
                        r_id[1] <= r_id[0] + 1'b1;
                    end
                end
                else if ( r_busy[p] ) begin
                    if ( accepted[p] ) begin
                        r_id[p] <= r_id[p] + P_REQ_ID_WIDTH'(2);
                    end
                    if ( accepted[p] || ~r_valid[p] ) begin
                        /* The bus is free on this edge: present the next block,
                           or finish                                             */
                        if ( r_remaining[p] == '0 ) begin
                            r_valid[p] <= 1'b0;
                            r_busy[p]  <= 1'b0;
                        end
                        else if ( has_credit[p] ) begin
                            r_address[p]   <= f_nmp_blk_to_addr( r_blk[p] );
                            r_blk[p]       <= r_blk[p] + P_NMP_BLK_ADDR_WIDTH'(2);
                            r_remaining[p] <= r_remaining[p] - 1'b1;
                            r_valid[p]     <= 1'b1;
                        end
                        else begin
                            r_valid[p] <= 1'b0;                               /* wait for credits */
                        end
                    end
                    /* else: request on the bus, held until ready */
                end
            end
        end
    end
endgenerate

/* done: one pulse when the last of the two lanes finishes */
always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_done <= 1'b0;
    end
    else begin
        r_done <= ( lane_done[0] & ( lane_done[1] | ~r_busy[1] ) )
                | ( lane_done[1] & ( lane_done[0] | ~r_busy[0] ) );
    end
end

/**************/
/* STATISTICS */
/**************/
/* NMP_NO_STATS: synthesis only, see nmp_head_engine.sv */
`ifndef NMP_NO_STATS
always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        stall_credit_cnt_o <= 32'd0;
        wait_picked_cnt_o  <= 32'd0;
    end
    else begin
        if ( start_i && ~r_busy[0] && ~r_busy[1] ) begin
            stall_credit_cnt_o <= 32'd0;
            wait_picked_cnt_o  <= 32'd0;
        end
        else begin
            if ( ( r_busy[0] && ~r_valid[0] && ~has_credit[0] && r_remaining[0] != '0 )
              || ( r_busy[1] && ~r_valid[1] && ~has_credit[1] && r_remaining[1] != '0 ) ) begin
                stall_credit_cnt_o <= stall_credit_cnt_o + 1'b1;
            end
            if ( ( r_valid[0] && ~ready[0] ) || ( r_valid[1] && ~ready[1] ) ) begin
                wait_picked_cnt_o <= wait_picked_cnt_o + 1'b1;
            end
        end
    end
end

`else
assign stall_credit_cnt_o = 32'd0;
assign wait_picked_cnt_o  = 32'd0;
`endif

`ifdef DEBUG
always @ ( posedge clock_i ) begin
    if ( reset_ni && start_i && ~r_busy[0] && ~r_busy[1] ) begin
        if ( base_blk_i[0] ) $display("[ NMP AG ]: ERROR base block %0d is odd at %0t", base_blk_i, $time);
        if ( n_blk_i[0]    ) $display("[ NMP AG ]: ERROR n_blk %0d is odd at %0t", n_blk_i, $time);
    end
end
`endif

endmodule
