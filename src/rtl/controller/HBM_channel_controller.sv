`timescale 1ps / 1ps

`include "dfi_interface.svh"
`include "commands.svh"
`include "hbm_controller.svh"
`include "hbm_timing_constraints.svh"

module HBM_channel_controller (
    input logic             dfi_clk_buf,
    input logic           	dfi_rst_n,
    input logic            	dfi_rst_buf_n,

    `DEFINE_DFI_MASTER_PORTS,

    /* Request port, v2 (2026-09-15): TWO LANES, one per pseudo-channel, each
       with a same-cycle ready.

       Lane p serves banks [16p, 16p+15]. A request is taken on the edge that
       ends a cycle in which req_valid_ps<p> and req_ready_ps<p> are both high;
       everything the controller needs is sampled on that edge, so the
       requester may put a new request on the lane every cycle. ready is
       combinational: reset released, the address maps to this lane's
       pseudo-channel, and the target bank's translator queue is empty.

       Why two lanes: the two halves of the controller behind this port are
       already independent (translators 0-15 / 16-31, one RAS and one CAS
       arbiter per PS, one CAS RAM set per PS, one read return per PS), and
       each PS can move one 256-bit beat per cycle. One lane at one request
       per cycle would reach half of that; the old single lane with its
       registered request_picked reached a quarter.

       What the old contract required, and why it is gone: request_picked was
       registered, and the CAS RAMs were written in the picked cycle from the
       bus, so the bus had to stay stable for two cycles per request. Now the
       CAS RAMs are written on the accept edge itself, from the bus, gated by
       the same combinational condition that makes the translator accept.  */
    input  logic [31:0]                 req_address_ps0,
    input  logic [1:0]                  req_request_ps0,
    input  logic [P_DATA_WIDTH-1:0]     req_write_data_ps0,
    input  logic [P_REQ_ID_WIDTH-1:0]   req_id_ps0,
    input  logic                        req_valid_ps0,
    output logic                        req_ready_ps0,

    input  logic [31:0]                 req_address_ps1,
    input  logic [1:0]                  req_request_ps1,
    input  logic [P_DATA_WIDTH-1:0]     req_write_data_ps1,
    input  logic [P_REQ_ID_WIDTH-1:0]   req_id_ps1,
    input  logic                        req_valid_ps1,
    output logic                        req_ready_ps1,

    output logic                       reset_hbm_controller,

    output logic                       rd_data_valid_ps0,
    output logic                       rd_data_valid_ps1,
    output logic [P_REQ_ID_WIDTH-1:0]  rd_data_req_id_ps0,
    output logic [P_DATA_WIDTH-1:0]    rd_data_ps0,
    output logic [P_REQ_ID_WIDTH-1:0]  rd_data_req_id_ps1,
    output logic [P_DATA_WIDTH-1:0]    rd_data_ps1

);

/* ADDRESS MAPPING POLICY, as three functions so both lanes share one copy.
   Bit for bit the same selections as the generate block that used to sit
   further down (policy 1 is the one in use; 2-5 were marked "to be adjusted"
   there and are carried over unchanged).                                   */
function automatic logic [P_ROW_ADDR_WIDTH-1:0] f_row_of ( input logic [31:0] a );
    case ( P_MAPPING_POLICY )
        1:       f_row_of = a[28:15];                   /* 14R-5C-2BG-2B-PC */
        2:       f_row_of = a[26:13];                   /* 14R-5C-2B-2BG-PC */
        3:       f_row_of = a[21:8];                    /* PC-2BG-2B-14R-5C */
        4:       f_row_of = a[26:13];                   /* 14R-PC-2BG-2B-5C */
        default: f_row_of = a[26:13];                   /* 14R-2BG-2B-5C-PC */
    endcase
endfunction

function automatic logic [P_COL_ADDR_WIDTH-1:0] f_col_of ( input logic [31:0] a );
    case ( P_MAPPING_POLICY )
        1:       f_col_of = { a[14:10], 1'b1 };
        2:       f_col_of = { a[12:8],  1'b1 };
        3:       f_col_of = { a[7:3],   1'b1 };
        4:       f_col_of = { a[7:3],   1'b1 };
        default: f_col_of = { a[8:4],   1'b1 };
    endcase
endfunction

/* Five bits: [4] is the pseudo-channel, [3:0] the bank inside it */
function automatic logic [P_BA_ADDR_WIDTH-1:0] f_bank_of ( input logic [31:0] a );
    case ( P_MAPPING_POLICY )
        1:       f_bank_of = { a[2], a[6:3] };
        2:       f_bank_of = { a[2], a[4:3], a[6:5] };
        3:       f_bank_of = a[26:22];
        4:       f_bank_of = a[12:8];
        default: f_bank_of = { a[2], a[12:9] };
    endcase
endfunction

/* Per-lane decode */
logic [P_ROW_ADDR_WIDTH-1 : 0]               row_address_ps0,    row_address_ps1;
logic [P_COL_ADDR_WIDTH-1 : 0]               column_address_ps0, column_address_ps1;
logic [P_BA_ADDR_WIDTH-1  : 0]               bank_address_ps0,   bank_address_ps1;

assign row_address_ps0    = f_row_of ( req_address_ps0 );
assign column_address_ps0 = f_col_of ( req_address_ps0 );
assign bank_address_ps0   = f_bank_of( req_address_ps0 );
assign row_address_ps1    = f_row_of ( req_address_ps1 );
assign column_address_ps1 = f_col_of ( req_address_ps1 );
assign bank_address_ps1   = f_bank_of( req_address_ps1 );

logic  [0 : P_TOTAL_PER_CHANNEL_BANK_N - 1]  cmd_picked_bank;
logic  [3:0]                                 cmd_bank                 [0 : P_TOTAL_PER_CHANNEL_BANK_N - 1];
logic  [P_ROW_ADDR_WIDTH-1 : 0]              row_address_bank         [0 : P_TOTAL_PER_CHANNEL_BANK_N - 1];

logic [3:0]                                  cmd_dispatcher           [0 : P_TOTAL_PER_CHANNEL_BANK_N - 1];
logic [P_ROW_ADDR_WIDTH-1 : 0]               row_addr_dispatcher      [0 : P_TOTAL_PER_CHANNEL_BANK_N - 1];
logic                                        cmd_picked_dispatcher    [0 : P_TOTAL_PER_CHANNEL_BANK_N - 1];

logic [(P_BA_N_PS*2)-1:0]                    served_ras;
logic [(P_BA_N_PS*2)-1:0]                    served_cas;


/* Request ID and command ID - for tracking and debugging */
/* From extern to dispatcher */
logic [P_REQ_ID_WIDTH-1:0] input_req_id    [0 : P_TOTAL_PER_CHANNEL_BANK_N-1];

/* From dispatcher to bank scheduler */
logic [P_REQ_ID_WIDTH-1:0] req_id          [0 : P_TOTAL_PER_CHANNEL_BANK_N-1];
logic [P_CMD_ID_WIDTH-1:0] cmd_id          [0 : P_TOTAL_PER_CHANNEL_BANK_N-1];

/* From bank scheduler to channel scheduler */
logic [P_REQ_ID_WIDTH-1:0] req_id_bank     [0 : P_TOTAL_PER_CHANNEL_BANK_N-1];
logic [P_CMD_ID_WIDTH-1:0] cmd_id_bank     [0 : P_TOTAL_PER_CHANNEL_BANK_N-1];


logic [P_TOTAL_PER_CHANNEL_BANK_N-1:0] request_picked;      /* registered ack of each translator: kept, no longer used here */
logic [P_TOTAL_PER_CHANNEL_BANK_N-1:0] request_ready;       /* queue empty, per translator, same cycle */
logic [P_TOTAL_PER_CHANNEL_BANK_N-1:0] request_valid;

/*******************************************************/
/* ACCEPT, per lane, same cycle                        */
/*******************************************************/
/* ready = reset released
         & the address really belongs to this lane's pseudo-channel
         & the target bank's translator has an empty queue.
   The PS check is deliberate: a lane that silently rerouted a request to
   the other half would corrupt data; one that refuses it stalls loudly
   (and says so under DEBUG).                                                */
logic accept_ps0, accept_ps1;

assign req_ready_ps0 = reset_hbm_controller & ~bank_address_ps0[4] & request_ready[ { 1'b0, bank_address_ps0[3:0] } ];
assign req_ready_ps1 = reset_hbm_controller &  bank_address_ps1[4] & request_ready[ { 1'b1, bank_address_ps1[3:0] } ];

assign accept_ps0 = req_valid_ps0 & req_ready_ps0;
assign accept_ps1 = req_valid_ps1 & req_ready_ps1;

/* One-hot valid to the translators: lane 0 can only hit 0-15, lane 1 only 16-31 */
assign request_valid = ( { { (P_TOTAL_PER_CHANNEL_BANK_N-1) { 1'b0 } }, accept_ps0 } << { 1'b0, bank_address_ps0[3:0] } )
                     | ( { { (P_TOTAL_PER_CHANNEL_BANK_N-1) { 1'b0 } }, accept_ps1 } << { 1'b1, bank_address_ps1[3:0] } );

`ifdef DEBUG
always @ ( posedge dfi_clk_buf ) begin
    if ( reset_hbm_controller && req_valid_ps0 &&  bank_address_ps0[4] )
        $display("[ CONTROLLER ]: WARNING lane PS0 holds a PS1 address 0x%08x, refused at %0t", req_address_ps0, $time);
    if ( reset_hbm_controller && req_valid_ps1 && ~bank_address_ps1[4] )
        $display("[ CONTROLLER ]: WARNING lane PS1 holds a PS0 address 0x%08x, refused at %0t", req_address_ps1, $time);
end
`endif

logic [P_REQ_ID_WIDTH-1:0] counter_requests;

/* CAS RAM writes: on the accept edge, straight from the lane's bus.
   Read requests only need {bank, column}; writes need the data as well.   */
logic rd_blk_ram_write_en_ps0, rd_blk_ram_write_en_ps1;
logic wr_blk_ram_write_en_ps0, wr_blk_ram_write_en_ps1;

assign rd_blk_ram_write_en_ps0 = accept_ps0 &  req_request_ps0[0];
assign rd_blk_ram_write_en_ps1 = accept_ps1 &  req_request_ps1[0];
assign wr_blk_ram_write_en_ps0 = accept_ps0 & ~req_request_ps0[0];
assign wr_blk_ram_write_en_ps1 = accept_ps1 & ~req_request_ps1[0];

/* With a REQ_to_CMD_translator queue we just have 128 inflight requests, no more! This could be even optimized with smaller queues, and this can meet the time in implementation */
/* The hook, not the ticket: only the low bits of the id pick the CAS slot.
   Must track P_REQ_ID_CAS_RAM_WIDTH, never be a hardcoded slice.            */
logic [P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-2:0] blk_ram_wrt_addr_ps0, blk_ram_wrt_addr_ps1;
assign blk_ram_wrt_addr_ps0 = { req_id_ps0[P_REQ_ID_CAS_RAM_WIDTH-1:0], bank_address_ps0[3:0] };
assign blk_ram_wrt_addr_ps1 = { req_id_ps1[P_REQ_ID_CAS_RAM_WIDTH-1:0], bank_address_ps1[3:0] };

logic  [P_DATA_WIDTH-1 : 0] ram_cas_out_ps0;
logic  [P_DATA_WIDTH-1 : 0] ram_cas_out_ps1;


logic  [P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-2:0] wr_ram_cas_address_req_id_ps0;
logic  [P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-2:0] wr_ram_cas_address_req_id_ps1;

logic  [P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-2:0] rd_ram_cas_address_req_id_ps0;
logic  [P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-2:0] rd_ram_cas_address_req_id_ps1;

logic  [P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH-1 : 0] wr_ram_cas_address_out_ps0;
logic  [P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH-1 : 0] wr_ram_cas_address_out_ps1;

logic  [P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH-1 : 0] rd_ram_cas_address_out_ps0;
logic  [P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH-1 : 0] rd_ram_cas_address_out_ps1;

/* ADDRESS MAPPING POLICY: see f_row_of / f_col_of / f_bank_of at the top */

/* TRACK THE NUMBER OF REQUESTS (debug only). Two lanes can accept in the
   same cycle, hence the 2-bit add.                                          */
always @(posedge dfi_clk_buf or negedge reset_hbm_controller ) begin
    if ( reset_hbm_controller == 1'b0 ) begin
        counter_requests <= { P_REQ_ID_WIDTH { 1'b0 } };
    end
    else begin
        if ( accept_ps0 | accept_ps1 ) begin
            counter_requests <= counter_requests + { { (P_REQ_ID_WIDTH-1) { 1'b0 } }, accept_ps0 }
                                                 + { { (P_REQ_ID_WIDTH-1) { 1'b0 } }, accept_ps1 };
            `ifdef DEBUG
                if ( accept_ps0 ) $display("[ CONTROLLER ]: PS0 accepted id %0d bank %0d at %0t", req_id_ps0, bank_address_ps0[3:0], $time);
                if ( accept_ps1 ) $display("[ CONTROLLER ]: PS1 accepted id %0d bank %0d at %0t", req_id_ps1, bank_address_ps1[3:0], $time);
            `endif
        end
    end
end


/* Each translator sees the bus of its own lane */
always_comb begin
    foreach (input_req_id[i]) input_req_id[i] = ( i < P_BA_N_PS ) ? req_id_ps0 : req_id_ps1;
end



/* CAS BUFFERS */
/* | WRT DATA | BANK ADDRESS | COL ADDRESS | */
block_ram #
(
    .ADDR_WIDTH(P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-1),
    .DATA_WIDTH(P_DATA_WIDTH)
)
cas_data_ps0
(
    .data_in(req_write_data_ps0),
    .read_addr(wr_ram_cas_address_req_id_ps0),

    .write_addr(blk_ram_wrt_addr_ps0),
    .wr_en(wr_blk_ram_write_en_ps0),
    .clk(dfi_clk_buf),
    .data_out(ram_cas_out_ps0)
);

block_ram #
(
    .ADDR_WIDTH(P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-1),
    .DATA_WIDTH(P_DATA_WIDTH)
)
cas_data_ps1
(
    .data_in(req_write_data_ps1),
    .read_addr(wr_ram_cas_address_req_id_ps1),
    .write_addr(blk_ram_wrt_addr_ps1),
    .wr_en(wr_blk_ram_write_en_ps1),
    .clk(dfi_clk_buf),
    .data_out(ram_cas_out_ps1)
);


block_ram #
(
    .ADDR_WIDTH(P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-1),
    .DATA_WIDTH(P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH)
)
wr_cas_address_ps0
(
    .data_in({bank_address_ps0, column_address_ps0}),
    .read_addr(wr_ram_cas_address_req_id_ps0),
    .write_addr(blk_ram_wrt_addr_ps0),
    .wr_en(wr_blk_ram_write_en_ps0),
    .clk(dfi_clk_buf),
    .data_out(wr_ram_cas_address_out_ps0)
);

block_ram #
(
    .ADDR_WIDTH(P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-1),
    .DATA_WIDTH(P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH)
)
wr_cas_address_ps1
(
    .data_in({bank_address_ps1, column_address_ps1}),
    .read_addr(wr_ram_cas_address_req_id_ps1),
    .write_addr(blk_ram_wrt_addr_ps1),
    .wr_en(wr_blk_ram_write_en_ps1),
    .clk(dfi_clk_buf),
    .data_out(wr_ram_cas_address_out_ps1)
);


// READ ADDRESS BRAM - NOT REALLY NEEDED
block_ram #
(
    .ADDR_WIDTH(P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-1),
    .DATA_WIDTH(P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH)
)
rd_cas_address_ps0
(
    .data_in({bank_address_ps0, column_address_ps0}),
    .read_addr(rd_ram_cas_address_req_id_ps0),
    .write_addr(blk_ram_wrt_addr_ps0),
    .wr_en(rd_blk_ram_write_en_ps0),
    .clk(dfi_clk_buf),
    .data_out(rd_ram_cas_address_out_ps0)
);

block_ram #
(
    .ADDR_WIDTH(P_REQ_ID_CAS_RAM_WIDTH+P_BA_ADDR_WIDTH-1),
    .DATA_WIDTH(P_BA_ADDR_WIDTH+P_COL_ADDR_WIDTH)
)
rd_cas_address_ps1
(
    .data_in({bank_address_ps1, column_address_ps1}),
    .read_addr(rd_ram_cas_address_req_id_ps1),
    .write_addr(blk_ram_wrt_addr_ps1),
    .wr_en(rd_blk_ram_write_en_ps1),
    .clk(dfi_clk_buf),
    .data_out(rd_ram_cas_address_out_ps1)
);

genvar i;
generate
    for ( i = 0; i < P_TOTAL_PER_CHANNEL_BANK_N; i = i + 1 ) begin : translator_bank_scheduler
            REQ_to_CMD_translator #(
//                .P_REQ_WIDTH       (2),
//                .P_ADDR_WIDTH      (32),
//                .P_DATA_WIDTH      (P_DATA_WIDTH),
//                .P_ROW_ADDR_WIDTH  (P_ROW_ADDR_WIDTH),
//                .P_COL_ADDR_WIDTH  (P_COL_ADDR_WIDTH),
//                .P_BA_ADDR_WIDTH   (P_BA_ADDR_WIDTH),
//                .P_REQ_ID_WIDTH    (P_REQ_ID_WIDTH),
//                .P_CMD_ID_WIDTH    (P_CMD_ID_WIDTH),


//                .P_QUEUE_LEN       (P_QUEUE_LEN  ),
//                .P_WRT_REQ         (P_WRT_REQ    ),
//                .P_RD_REQ          (P_RD_REQ     ),
//                .P_GENERAL_NOP     (P_GENERAL_NOP),
//                .P_ROW_NOP		   (P_ROW_NOP    ),
//                .P_ROW_ACT		   (P_ROW_ACT    ),
//                .P_ROW_PRE		   (P_ROW_PRE    ),
//                .P_ROW_PREA	       (P_ROW_PREA   ),
//                .P_COL_WRT		   (P_COL_WRT    ),
//                .P_COL_RD          (P_COL_RD     )
            ) REQ_to_CMD_translator_i (
                .clk               (dfi_clk_buf              ),
                .rst_n             (reset_hbm_controller     ),
                .input_req_id      (input_req_id[i]          ),
                .input_request     ( ( i < P_BA_N_PS ) ? req_request_ps0 : req_request_ps1 ),
                .row_address       ( ( i < P_BA_N_PS ) ? row_address_ps0 : row_address_ps1 ),
                .request_valid     (request_valid[i]         ),
                .request_picked    (request_picked[i]        ),
                .request_ready     (request_ready[i]         ),
                .req_id            (req_id[i]                ),
                .cmd_id            (cmd_id[i]                ),
                .cmd_picked        (cmd_picked_dispatcher[i] ),
                .cmd               (cmd_dispatcher[i]        ),
                .row_addr          (row_addr_dispatcher[i]   )
            );


            bank_scheduler #(
//                .P_ROW_ADDR_WIDTH          (P_ROW_ADDR_WIDTH ),
//                .P_COL_ADDR_WIDTH          (P_COL_ADDR_WIDTH ),
//                .P_BA_ADDR_WIDTH           (P_BA_ADDR_WIDTH  ),
//                .P_DATA_WIDTH              (P_DATA_WIDTH     ),
                .P_BANK_INDEX              (i                )
//                .P_GENERAL_NOP             (P_GENERAL_NOP    ),
//                .P_ROW_NOP                 (P_ROW_NOP        ),
//                .P_ROW_ACT                 (P_ROW_ACT        ),
//                .P_ROW_PRE                 (P_ROW_PRE        ),
//                .P_ROW_PREA                (P_ROW_PREA       ),
//                .P_ROW_REFPB               (P_ROW_REFPB      ),
//                .P_COL_WRT                 (P_COL_WRT        ),
//                .P_COL_RD                  (P_COL_RD         ),
//                .P_REQ_ID_WIDTH            (P_REQ_ID_WIDTH   ),
//                .P_CMD_ID_WIDTH            (P_CMD_ID_WIDTH   ),

//                .tRCD                      (tRCD   ),
//                .tRP                       (tRP    ),
//                .tRC                       (tRC    ),
//                .tRAS                      (tRAS   ),
//                .tWL                       (tWL    ),
//                .tRL                       (tRL    ),
//                .tRTPl                     (tRTPl  ),
//                .tWR                       (tWR    ),
//                .tBURST                    (tBURST ),
//                .tRFCpb                    (tRFCpb ),
//                .tREFP                     (tREFP  )
            ) bank_scheduler_i (
                .clock_i                       (dfi_clk_buf ),
                .reset_ni                     (reset_hbm_controller   ),

                .req_id_req_to_cmd_translator         (req_id[i]                ),
                .cmd_id_req_to_cmd_translator         (cmd_id[i]                ),
                .cmd_req_to_cmd_translator            (cmd_dispatcher[i]        ),
                .row_addr_req_to_cmd_translator       (row_addr_dispatcher[i]   ),
                .cmd_picked_req_to_cmd_translator     (cmd_picked_dispatcher[i] ),

                .cmd_picked_bank           (cmd_picked_bank[i]     ),
                .req_id_bank               (req_id_bank[i]         ),
                .cmd_id_bank               (cmd_id_bank[i]         ),
                .cmd_bank                  (cmd_bank[i]            ),
                .row_address_bank          (row_address_bank[i]    ),
                .served_ras                (served_ras[i]          ),
                .served_cas                (served_cas[i]          )
            );
    end
endgenerate


channel_scheduler  channel_scheduler_u (
    .clock_i                         ( dfi_clk_buf                   ),
    .reset_ni                        ( dfi_rst_n                     ),

    .dfi_rst_buf_n                   ( dfi_rst_buf_n                 ),
    .dfi_init_start                  ( dfi_init_start                ),
    .dfi_aw_ck_p0                    ( dfi_aw_ck_p0                  ),
    .dfi_aw_cke_p0                   ( dfi_aw_cke_p0                 ),
    .dfi_aw_row_p0                   ( dfi_aw_row_p0                 ),
    .dfi_aw_col_p0                   ( dfi_aw_col_p0                 ),
    .dfi_dw_wrdata_p0                ( dfi_dw_wrdata_p0              ),
    .dfi_dw_wrdata_mask_p0           ( dfi_dw_wrdata_mask_p0         ),
    .dfi_dw_wrdata_dbi_p0            ( dfi_dw_wrdata_dbi_p0          ),
    .dfi_dw_wrdata_par_p0            ( dfi_dw_wrdata_par_p0          ),
    .dfi_dw_wrdata_dq_en_p0          ( dfi_dw_wrdata_dq_en_p0        ),
    .dfi_dw_wrdata_par_en_p0         ( dfi_dw_wrdata_par_en_p0       ),
    .dfi_aw_ck_p1                    ( dfi_aw_ck_p1                  ),
    .dfi_aw_cke_p1                   ( dfi_aw_cke_p1                 ),
    .dfi_aw_row_p1                   ( dfi_aw_row_p1                 ),
    .dfi_aw_col_p1                   ( dfi_aw_col_p1                 ),
    .dfi_dw_wrdata_p1                ( dfi_dw_wrdata_p1              ),
    .dfi_dw_wrdata_mask_p1           ( dfi_dw_wrdata_mask_p1         ),
    .dfi_dw_wrdata_dbi_p1            ( dfi_dw_wrdata_dbi_p1          ),
    .dfi_dw_wrdata_par_p1            ( dfi_dw_wrdata_par_p1          ),
    .dfi_dw_wrdata_dq_en_p1          ( dfi_dw_wrdata_dq_en_p1        ),
    .dfi_dw_wrdata_par_en_p1         ( dfi_dw_wrdata_par_en_p1       ),
    .dfi_aw_ck_dis                   ( dfi_aw_ck_dis                 ),
    .dfi_lp_pwr_e_req                ( dfi_lp_pwr_e_req              ),
    .dfi_lp_sr_e_req                 ( dfi_lp_sr_e_req               ),
    .dfi_lp_pwr_x_req                ( dfi_lp_pwr_x_req              ),
    .dfi_aw_tx_indx_ld               ( dfi_aw_tx_indx_ld             ),
    .dfi_dw_tx_indx_ld               ( dfi_dw_tx_indx_ld             ),
    .dfi_dw_rx_indx_ld               ( dfi_dw_rx_indx_ld             ),
    .dfi_ctrlupd_ack                 ( dfi_ctrlupd_ack               ),
    .dfi_phyupd_req                  ( dfi_phyupd_req                ),
    .dfi_lp_pwr_x_e_req              ( dfi_lp_pwr_x_e_req            ),
    .dfi_init_complete               ( dfi_init_complete             ),
    .dfi_dw_rddata_valid             ( dfi_dw_rddata_valid           ),
    .dfi_dw_rddata_p0                ( dfi_dw_rddata_p0              ),
    .dfi_dw_rddata_dm_p0             ( dfi_dw_rddata_dm_p0           ),
    .dfi_dw_rddata_dbi_p0            ( dfi_dw_rddata_dbi_p0          ),
    .dfi_dw_rddata_par_p0            ( dfi_dw_rddata_par_p0          ),
    .dfi_dw_rddata_p1                ( dfi_dw_rddata_p1              ),
    .dfi_dw_rddata_dm_p1             ( dfi_dw_rddata_dm_p1           ),
    .dfi_dw_rddata_dbi_p1            ( dfi_dw_rddata_dbi_p1          ),
    .dfi_dw_rddata_par_p1            ( dfi_dw_rddata_par_p1          ),
    .dfi_ctrlupd_req                 ( dfi_ctrlupd_req               ),
    .dfi_phyupd_ack                  ( dfi_phyupd_ack                ),

    .cmd_picked_bank                 ( cmd_picked_bank               ),
    .req_id_bank                     ( req_id_bank                   ),
    .cmd_id_bank                     ( cmd_id_bank                   ),
    .cmd_bank                        ( cmd_bank                      ),

    .served_ras                      ( served_ras                    ),
    .served_cas                      ( served_cas                    ),

    .reset_hbm_controller            ( reset_hbm_controller          ),

    .ram_cas_out_ps0                 ( ram_cas_out_ps0               ),
    .ram_cas_out_ps1                 ( ram_cas_out_ps1               ),

    .row_address_bank                ( row_address_bank              ),


    .wr_ram_cas_address_req_id_ps0   ( wr_ram_cas_address_req_id_ps0 ),
    .wr_ram_cas_address_req_id_ps1   ( wr_ram_cas_address_req_id_ps1 ),

    .rd_ram_cas_address_req_id_ps0   ( rd_ram_cas_address_req_id_ps0 ),
    .rd_ram_cas_address_req_id_ps1   ( rd_ram_cas_address_req_id_ps1 ),

    .wr_ram_cas_address_out_ps0      ( wr_ram_cas_address_out_ps0    ),
    .wr_ram_cas_address_out_ps1      ( wr_ram_cas_address_out_ps1    ),

    .rd_ram_cas_address_out_ps0      ( rd_ram_cas_address_out_ps0    ),
    .rd_ram_cas_address_out_ps1      ( rd_ram_cas_address_out_ps1    ),

    .rd_data_valid_ps0               ( rd_data_valid_ps0             ),
    .rd_data_valid_ps1               ( rd_data_valid_ps1             ),
    .rd_data_req_id_ps0              ( rd_data_req_id_ps0            ),
    .rd_data_ps0                     ( rd_data_ps0                   ),
    .rd_data_req_id_ps1              ( rd_data_req_id_ps1            ),
    .rd_data_ps1                     ( rd_data_ps1                   )
);

endmodule