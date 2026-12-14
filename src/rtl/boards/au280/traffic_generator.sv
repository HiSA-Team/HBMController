`timescale 1ps/1ps

`include "hbm_controller.svh"

/******************************************************************************/
/* TRAFFIC GENERATOR - one lane (pseudo-channel) of an HBM_channel_controller */
/*                                                                            */
/* A rising edge of start_i replays the first n_requests_i entries of the     */
/* request RAM on the lane, in order, one per cycle while the controller is   */
/* ready. Every read return is stored in the result RAM at the index of its   */
/* request: the request id is that index, so result N belongs to request N    */
/* whatever the order of the returns.                                         */
/*                                                                            */
/* Request RAM entry: { read, address[31:0], write_data[255:0] }.             */
/* Every address must map to this lane's pseudo-channel, or the lane stalls.  */
/*                                                                            */
/* Reads accepted and not yet returned never exceed P_RD_ID_BUFFER_LEN, the   */
/* depth of the controller's read-id FIFO, which has no backpressure.         */
/******************************************************************************/

module traffic_generator #(
    parameter P_INDEX_WIDTH = 11,   /* request and result RAM depth: 2**P_INDEX_WIDTH */
    parameter P_RAM_LATENCY = 2     /* read latency of the request RAM, in cycles     */
)(
    input  logic                        clock_i,
    input  logic                        reset_ni,

    /* Control and status */
    input  logic                        start_i,            /* rising edge: start a run         */
    input  logic [P_INDEX_WIDTH:0]      n_requests_i,       /* entries to replay                */
    output logic                        done_o,             /* all accepted, all reads returned */
    output logic [P_INDEX_WIDTH:0]      rd_returned_cnt_o,
    output logic [31:0]                 cycles_o,           /* length of the run                */

    /* Request RAM, read port */
    output logic [P_INDEX_WIDTH-1:0]    req_ram_addr_o,
    input  logic [P_DATA_WIDTH+32:0]    req_ram_data_i,

    /* Result RAM, write port */
    output logic                        res_ram_we_o,
    output logic [P_INDEX_WIDTH-1:0]    res_ram_addr_o,
    output logic [P_DATA_WIDTH-1:0]     res_ram_data_o,

    /* HBM_channel_controller request port, one lane */
    output logic [31:0]                 req_address_o,
    output logic [P_REQ_WIDTH-1:0]      req_request_o,
    output logic [P_DATA_WIDTH-1:0]     req_write_data_o,
    output logic [P_REQ_ID_WIDTH-1:0]   req_id_o,
    output logic                        req_valid_o,
    input  logic                        req_ready_i,

    /* HBM_channel_controller read return, same lane */
    input  logic                        rd_data_valid_i,
    input  logic [P_REQ_ID_WIDTH-1:0]   rd_data_req_id_i,
    input  logic [P_DATA_WIDTH-1:0]     rd_data_i
);

localparam LP_ENTRY_WIDTH       = P_DATA_WIDTH + 33;
localparam LP_QUEUE_LEN         = 8;    /* at least P_RAM_LATENCY + 2, to sustain one request per cycle */
localparam LP_QUEUE_INDEX_WIDTH = $clog2(LP_QUEUE_LEN);
localparam LP_INFLIGHT_WIDTH    = $clog2(P_RD_ID_BUFFER_LEN + 1);

logic                             r_start;
logic                             r_running;
logic [P_INDEX_WIDTH:0]           r_n_requests;
logic [P_INDEX_WIDTH:0]           r_fetch_idx;        /* next entry to read from the request RAM      */
logic [P_INDEX_WIDTH:0]           r_accepted_cnt;     /* requests accepted, and id of the next one    */
logic [P_RAM_LATENCY-1:0]         r_fetch_valid;      /* entries travelling through the request RAM   */
logic [LP_QUEUE_INDEX_WIDTH:0]    r_pending_cnt;      /* entries fetched and not yet out of the queue */

logic [LP_ENTRY_WIDTH-1:0]        queue [0:LP_QUEUE_LEN-1];
logic [LP_QUEUE_INDEX_WIDTH-1:0]  r_queue_head;
logic [LP_QUEUE_INDEX_WIDTH-1:0]  r_queue_tail;
logic [LP_QUEUE_INDEX_WIDTH:0]    r_queue_cnt;

logic [LP_ENTRY_WIDTH-1:0]        r_out_entry;        /* the request on the lane */
logic                             r_out_valid;

logic [LP_INFLIGHT_WIDTH-1:0]     r_rd_inflight_cnt;
logic                             r_rd_inflight_full;

logic                             start;
logic                             finish;
logic                             fetch;
logic                             queue_push;
logic                             queue_pop;
logic                             out_read;
logic                             accept;


/***************/
/* RUN CONTROL */
/***************/
assign start  = start_i & ~r_start & ~r_running;
assign finish = r_running & ( r_accepted_cnt == r_n_requests ) & ( r_rd_inflight_cnt == '0 );

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_start      <= 1'b0;
        r_running    <= 1'b0;
        r_n_requests <= '0;
        done_o       <= 1'b0;
        cycles_o     <= 32'd0;
    end
    else begin
        r_start <= start_i;

        if ( start ) begin
            r_running    <= 1'b1;
            r_n_requests <= n_requests_i;
            done_o       <= 1'b0;
            cycles_o     <= 32'd0;
        end
        else if ( finish ) begin
            r_running    <= 1'b0;
            done_o       <= 1'b1;
        end
        else if ( r_running ) begin
            cycles_o     <= cycles_o + 1'b1;
        end
    end
end


/*******************************/
/* REQUEST RAM -> QUEUE -> LANE */
/*******************************/
/* The RAM answers P_RAM_LATENCY cycles after the address and the lane can
   stall at any time, so the entries land in a small queue. An entry is
   fetched only if the queue has room for it.                               */
assign fetch          = r_running & ( r_fetch_idx != r_n_requests ) & ( r_pending_cnt < LP_QUEUE_LEN );
assign req_ram_addr_o = r_fetch_idx[P_INDEX_WIDTH-1:0];

assign queue_push     = r_fetch_valid[P_RAM_LATENCY-1];
assign queue_pop      = ( r_queue_cnt != '0 ) & ( ~r_out_valid | accept );

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_fetch_idx   <= '0;
        r_fetch_valid <= '0;
        r_pending_cnt <= '0;
        r_queue_head  <= '0;
        r_queue_tail  <= '0;
        r_queue_cnt   <= '0;
    end
    else begin
        r_fetch_valid <= P_RAM_LATENCY'( { r_fetch_valid, fetch } );
        r_pending_cnt <= r_pending_cnt + fetch      - queue_pop;
        r_queue_cnt   <= r_queue_cnt   + queue_push - queue_pop;

        if ( start ) begin
            r_fetch_idx <= '0;
        end
        else if ( fetch ) begin
            r_fetch_idx <= r_fetch_idx + 1'b1;
        end

        if ( queue_push ) begin
            r_queue_head <= r_queue_head + 1'b1;
        end

        if ( queue_pop ) begin
            r_queue_tail <= r_queue_tail + 1'b1;
        end
    end
end

always @ ( posedge clock_i ) begin
    if ( queue_push ) begin
        queue[r_queue_head] <= req_ram_data_i;
    end

    if ( queue_pop ) begin
        r_out_entry <= queue[r_queue_tail];
    end
end

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_out_valid    <= 1'b0;
        r_accepted_cnt <= '0;
    end
    else begin
        if ( queue_pop ) begin
            r_out_valid <= 1'b1;
        end
        else if ( accept ) begin
            r_out_valid <= 1'b0;
        end

        if ( start ) begin
            r_accepted_cnt <= '0;
        end
        else if ( accept ) begin
            r_accepted_cnt <= r_accepted_cnt + 1'b1;
        end
    end
end

assign out_read         = r_out_entry[P_DATA_WIDTH+32];

assign req_address_o    = r_out_entry[P_DATA_WIDTH+31:P_DATA_WIDTH];
assign req_request_o    = out_read ? P_RD_REQ : P_WRT_REQ;
assign req_write_data_o = r_out_entry[P_DATA_WIDTH-1:0];
assign req_id_o         = P_REQ_ID_WIDTH'( r_accepted_cnt );
assign req_valid_o      = r_out_valid & ~( out_read & r_rd_inflight_full );

assign accept           = req_valid_o & req_ready_i;


/****************/
/* READ RETURNS */
/****************/
always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        r_rd_inflight_cnt  <= '0;
        r_rd_inflight_full <= 1'b0;
        rd_returned_cnt_o  <= '0;
        res_ram_we_o       <= 1'b0;
    end
    else begin
        r_rd_inflight_cnt  <= r_rd_inflight_cnt + ( accept & out_read ) - rd_data_valid_i;
        /* Registered, so one accept late: hence the - 1 */
        r_rd_inflight_full <= ( r_rd_inflight_cnt >= P_RD_ID_BUFFER_LEN - 1 );
        res_ram_we_o       <= rd_data_valid_i;

        if ( start ) begin
            rd_returned_cnt_o <= '0;
        end
        else if ( rd_data_valid_i ) begin
            rd_returned_cnt_o <= rd_returned_cnt_o + 1'b1;
        end
    end
end

always @ ( posedge clock_i ) begin
    res_ram_addr_o <= rd_data_req_id_i[P_INDEX_WIDTH-1:0];
    res_ram_data_o <= rd_data_i;
end

endmodule
