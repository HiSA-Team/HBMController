`timescale 1ps/1ps

`include "hbm_controller.svh"

/******************************************************************************/
/* BOARD TOP FOR THE ALVEO U280 - bring-up of the controller on one channel   */
/*                                                                            */
/*   host <-PCIe-> XDMA -> AXI BRAM controller -> traffic_memory              */
/*                                                      |                     */
/*                               two traffic_generator, one per lane          */
/*                                                      |                     */
/*                               HBM_controller_top, N_CHANNELS = 1 -> HBM    */
/*                                                                            */
/* Clocks                                                                     */
/*   sysclk   100 MHz, SYSCLK0: HBM reference, APB, resets, vio_ctrl_0        */
/*   dfi_clk  450 MHz, DFI clock of channel 0: generators, vio_run_0, ILA     */
/*   axi_aclk 250 MHz, from the XDMA: host side of the memories               */
/*                                                                            */
/* Resets                                                                     */
/*   Stack 0 leaves reset by itself after power-on; vio_ctrl_0 can reset it   */
/*   again. Stack 1 stays in reset until vio_ctrl_0 turns it on.              */
/******************************************************************************/

module HBM_controller_au280_top (
    input  logic        sysclk0_p_i,
    input  logic        sysclk0_n_i,

    input  logic        pcie_refclk_p_i,
    input  logic        pcie_refclk_n_i,
    input  logic        pcie_resetn_i,
    input  logic [7:0]  pci_exp_rxp_i,
    input  logic [7:0]  pci_exp_rxn_i,
    output logic [7:0]  pci_exp_txp_o,
    output logic [7:0]  pci_exp_txn_o,

    output logic        hbm_cattrip_o
);

localparam LP_N_CHANNELS  = 1;
localparam LP_INDEX_WIDTH = 11;     /* 2048 requests per lane                          */
localparam LP_POR_WIDTH   = 16;     /* power-on reset: 2**16 cycles of sysclk, 0.65 ms */

/******************************************************************************/
/* Clocks and resets                                                          */
/******************************************************************************/

logic                       sysclk_ibuf;
logic                       sysclk;
logic                       dfi_clk_buf [0:15];
logic                       dfi_clk;

logic                       vio_reset;
logic                       vio_stack_1_on;
logic [LP_POR_WIDTH:0]      r_por_cnt = '0;
(* dont_touch = "true" *) logic r_reset_n_0 = 1'b0;
(* dont_touch = "true" *) logic r_reset_n_1 = 1'b0;

logic                       reset_hbm_controller [0:LP_N_CHANNELS-1];
logic [1:0]                 r_generator_reset_n;
(* ASYNC_REG = "TRUE" *) logic [1:0] r_ready_sync;
(* ASYNC_REG = "TRUE" *) logic [1:0] r_link_up_sync;

IBUFDS sysclk_ibufds_u (
    .I  ( sysclk0_p_i ),
    .IB ( sysclk0_n_i ),
    .O  ( sysclk_ibuf )
);

BUFG sysclk_bufg_u (
    .I  ( sysclk_ibuf ),
    .O  ( sysclk      )
);

assign dfi_clk = dfi_clk_buf[0];

/* The counter restarts on a reset from the VIO, so the reset is never shorter
   than the power-on one. Registers start from their initial values. */
always @ ( posedge sysclk ) begin
    if ( vio_reset ) begin
        r_por_cnt <= '0;
    end
    else if ( ~r_por_cnt[LP_POR_WIDTH] ) begin
        r_por_cnt <= r_por_cnt + 1'b1;
    end

    r_reset_n_0 <= r_por_cnt[LP_POR_WIDTH] & ~vio_reset;
    r_reset_n_1 <= r_por_cnt[LP_POR_WIDTH] & ~vio_reset & vio_stack_1_on;
end

/* The generators leave reset when the controller of channel 0 is ready */
always @ ( posedge dfi_clk ) begin
    r_generator_reset_n <= { r_generator_reset_n[0], reset_hbm_controller[0] };
end

/******************************************************************************/
/* Controller                                                                 */
/******************************************************************************/

logic [31:0]                req_address_ps0     [0:LP_N_CHANNELS-1];
logic [P_REQ_WIDTH-1:0]     req_request_ps0     [0:LP_N_CHANNELS-1];
logic [P_DATA_WIDTH-1:0]    req_write_data_ps0  [0:LP_N_CHANNELS-1];
logic [P_REQ_ID_WIDTH-1:0]  req_id_ps0          [0:LP_N_CHANNELS-1];
logic                       req_valid_ps0       [0:LP_N_CHANNELS-1];
logic                       req_ready_ps0       [0:LP_N_CHANNELS-1];

logic [31:0]                req_address_ps1     [0:LP_N_CHANNELS-1];
logic [P_REQ_WIDTH-1:0]     req_request_ps1     [0:LP_N_CHANNELS-1];
logic [P_DATA_WIDTH-1:0]    req_write_data_ps1  [0:LP_N_CHANNELS-1];
logic [P_REQ_ID_WIDTH-1:0]  req_id_ps1          [0:LP_N_CHANNELS-1];
logic                       req_valid_ps1       [0:LP_N_CHANNELS-1];
logic                       req_ready_ps1       [0:LP_N_CHANNELS-1];

logic                       rd_data_valid_ps0   [0:LP_N_CHANNELS-1];
logic                       rd_data_valid_ps1   [0:LP_N_CHANNELS-1];
logic [P_REQ_ID_WIDTH-1:0]  rd_data_req_id_ps0  [0:LP_N_CHANNELS-1];
logic [P_DATA_WIDTH-1:0]    rd_data_ps0         [0:LP_N_CHANNELS-1];
logic [P_REQ_ID_WIDTH-1:0]  rd_data_req_id_ps1  [0:LP_N_CHANNELS-1];
logic [P_DATA_WIDTH-1:0]    rd_data_ps1         [0:LP_N_CHANNELS-1];

HBM_controller_top #(
    .N_CHANNELS             ( LP_N_CHANNELS ),
    .P_APB_PCLK0_BUFFERED   ( 1             ),
    .P_APB_PCLK1_BUFFERED   ( 1             )
) hbm_controller_top_u (
    .HBM_REF_CLK_0          ( sysclk_ibuf           ),
    .ARESET_N_0             ( r_reset_n_0           ),
    .APB_PCLK_0             ( sysclk                ),
    .APB_PRESET_N_0         ( r_reset_n_0           ),
    .ARESET_N_1             ( r_reset_n_1           ),
    .APB_PCLK_1             ( sysclk                ),
    .APB_PRESET_N_1         ( r_reset_n_1           ),
    .dfi_clk_buf            ( dfi_clk_buf           ),
    .hbm_cattrip_output     ( hbm_cattrip_o         ),
    .req_address_ps0        ( req_address_ps0       ),
    .req_request_ps0        ( req_request_ps0       ),
    .req_write_data_ps0     ( req_write_data_ps0    ),
    .req_id_ps0             ( req_id_ps0            ),
    .req_valid_ps0          ( req_valid_ps0         ),
    .req_ready_ps0          ( req_ready_ps0         ),
    .req_address_ps1        ( req_address_ps1       ),
    .req_request_ps1        ( req_request_ps1       ),
    .req_write_data_ps1     ( req_write_data_ps1    ),
    .req_id_ps1             ( req_id_ps1            ),
    .req_valid_ps1          ( req_valid_ps1         ),
    .req_ready_ps1          ( req_ready_ps1         ),
    .reset_hbm_controller   ( reset_hbm_controller  ),
    .rd_data_valid_ps0      ( rd_data_valid_ps0     ),
    .rd_data_valid_ps1      ( rd_data_valid_ps1     ),
    .rd_data_req_id_ps0     ( rd_data_req_id_ps0    ),
    .rd_data_ps0            ( rd_data_ps0           ),
    .rd_data_req_id_ps1     ( rd_data_req_id_ps1    ),
    .rd_data_ps1            ( rd_data_ps1           )
);

/******************************************************************************/
/* Traffic generators and their memories, index = lane                        */
/******************************************************************************/

logic                       start;
logic [LP_INDEX_WIDTH:0]    n_requests;
logic                       done            [2];
logic [LP_INDEX_WIDTH:0]    rd_returned_cnt [2];
logic [31:0]                cycles          [2];

logic [LP_INDEX_WIDTH-1:0]  req_ram_addr    [2];
logic [P_DATA_WIDTH+32:0]   req_ram_data    [2];
logic                       res_ram_we      [2];
logic [LP_INDEX_WIDTH-1:0]  res_ram_addr    [2];
logic [P_DATA_WIDTH-1:0]    res_ram_data    [2];

logic                       axi_aclk;
logic                       bram_en;
logic [7:0]                 bram_we;
logic [LP_INDEX_WIDTH+7:0]  bram_addr;
logic [63:0]                bram_wrdata;
logic [63:0]                bram_rddata;

traffic_generator #(
    .P_INDEX_WIDTH      ( LP_INDEX_WIDTH )
) traffic_generator_ps0_u (
    .clock_i            ( dfi_clk                   ),
    .reset_ni           ( r_generator_reset_n[1]    ),
    .start_i            ( start                     ),
    .n_requests_i       ( n_requests                ),
    .done_o             ( done[0]                   ),
    .rd_returned_cnt_o  ( rd_returned_cnt[0]        ),
    .cycles_o           ( cycles[0]                 ),
    .req_ram_addr_o     ( req_ram_addr[0]           ),
    .req_ram_data_i     ( req_ram_data[0]           ),
    .res_ram_we_o       ( res_ram_we[0]             ),
    .res_ram_addr_o     ( res_ram_addr[0]           ),
    .res_ram_data_o     ( res_ram_data[0]           ),
    .req_address_o      ( req_address_ps0[0]        ),
    .req_request_o      ( req_request_ps0[0]        ),
    .req_write_data_o   ( req_write_data_ps0[0]     ),
    .req_id_o           ( req_id_ps0[0]             ),
    .req_valid_o        ( req_valid_ps0[0]          ),
    .req_ready_i        ( req_ready_ps0[0]          ),
    .rd_data_valid_i    ( rd_data_valid_ps0[0]      ),
    .rd_data_req_id_i   ( rd_data_req_id_ps0[0]     ),
    .rd_data_i          ( rd_data_ps0[0]            )
);

traffic_generator #(
    .P_INDEX_WIDTH      ( LP_INDEX_WIDTH )
) traffic_generator_ps1_u (
    .clock_i            ( dfi_clk                   ),
    .reset_ni           ( r_generator_reset_n[1]    ),
    .start_i            ( start                     ),
    .n_requests_i       ( n_requests                ),
    .done_o             ( done[1]                   ),
    .rd_returned_cnt_o  ( rd_returned_cnt[1]        ),
    .cycles_o           ( cycles[1]                 ),
    .req_ram_addr_o     ( req_ram_addr[1]           ),
    .req_ram_data_i     ( req_ram_data[1]           ),
    .res_ram_we_o       ( res_ram_we[1]             ),
    .res_ram_addr_o     ( res_ram_addr[1]           ),
    .res_ram_data_o     ( res_ram_data[1]           ),
    .req_address_o      ( req_address_ps1[0]        ),
    .req_request_o      ( req_request_ps1[0]        ),
    .req_write_data_o   ( req_write_data_ps1[0]     ),
    .req_id_o           ( req_id_ps1[0]             ),
    .req_valid_o        ( req_valid_ps1[0]          ),
    .req_ready_i        ( req_ready_ps1[0]          ),
    .rd_data_valid_i    ( rd_data_valid_ps1[0]      ),
    .rd_data_req_id_i   ( rd_data_req_id_ps1[0]     ),
    .rd_data_i          ( rd_data_ps1[0]            )
);

traffic_memory #(
    .P_INDEX_WIDTH      ( LP_INDEX_WIDTH )
) traffic_memory_u (
    .host_clk_i         ( axi_aclk      ),
    .host_en_i          ( bram_en       ),
    .host_we_i          ( bram_we       ),
    .host_addr_i        ( bram_addr     ),
    .host_wrdata_i      ( bram_wrdata   ),
    .host_rddata_o      ( bram_rddata   ),
    .clock_i            ( dfi_clk       ),
    .req_ram_addr_i     ( req_ram_addr  ),
    .req_ram_data_o     ( req_ram_data  ),
    .res_ram_we_i       ( res_ram_we    ),
    .res_ram_addr_i     ( res_ram_addr  ),
    .res_ram_data_i     ( res_ram_data  )
);

/******************************************************************************/
/* Host: XDMA as a PCIe to AXI bridge, BAR0 is the traffic memory             */
/******************************************************************************/

logic           pcie_refclk;
logic           pcie_refclk_gt;
logic           axi_aresetn;
logic           link_up;

logic [3:0]     axi_awid;
logic [63:0]    axi_awaddr;
logic [7:0]     axi_awlen;
logic [2:0]     axi_awsize;
logic [1:0]     axi_awburst;
logic           axi_awlock;
logic [3:0]     axi_awcache;
logic [2:0]     axi_awprot;
logic           axi_awvalid;
logic           axi_awready;
logic [63:0]    axi_wdata;
logic [7:0]     axi_wstrb;
logic           axi_wlast;
logic           axi_wvalid;
logic           axi_wready;
logic [3:0]     axi_bid;
logic [1:0]     axi_bresp;
logic           axi_bvalid;
logic           axi_bready;
logic [3:0]     axi_arid;
logic [63:0]    axi_araddr;
logic [7:0]     axi_arlen;
logic [2:0]     axi_arsize;
logic [1:0]     axi_arburst;
logic           axi_arlock;
logic [3:0]     axi_arcache;
logic [2:0]     axi_arprot;
logic           axi_arvalid;
logic           axi_arready;
logic [3:0]     axi_rid;
logic [63:0]    axi_rdata;
logic [1:0]     axi_rresp;
logic           axi_rlast;
logic           axi_rvalid;
logic           axi_rready;

IBUFDS_GTE4 pcie_refclk_ibufds_u (
    .I      ( pcie_refclk_p_i ),
    .IB     ( pcie_refclk_n_i ),
    .CEB    ( 1'b0            ),
    .O      ( pcie_refclk_gt  ),
    .ODIV2  ( pcie_refclk     )
);

xdma_0 xdma_u (
    .sys_clk        ( pcie_refclk       ),
    .sys_clk_gt     ( pcie_refclk_gt    ),
    .sys_rst_n      ( pcie_resetn_i     ),
    .user_lnk_up    ( link_up           ),
    .pci_exp_rxp    ( pci_exp_rxp_i     ),
    .pci_exp_rxn    ( pci_exp_rxn_i     ),
    .pci_exp_txp    ( pci_exp_txp_o     ),
    .pci_exp_txn    ( pci_exp_txn_o     ),
    .axi_aclk       ( axi_aclk          ),
    .axi_aresetn    ( axi_aresetn       ),
    .usr_irq_req    ( 1'b0              ),

    .m_axib_awid    ( axi_awid          ),
    .m_axib_awaddr  ( axi_awaddr        ),
    .m_axib_awlen   ( axi_awlen         ),
    .m_axib_awsize  ( axi_awsize        ),
    .m_axib_awburst ( axi_awburst       ),
    .m_axib_awlock  ( axi_awlock        ),
    .m_axib_awcache ( axi_awcache       ),
    .m_axib_awprot  ( axi_awprot        ),
    .m_axib_awvalid ( axi_awvalid       ),
    .m_axib_awready ( axi_awready       ),
    .m_axib_wdata   ( axi_wdata         ),
    .m_axib_wstrb   ( axi_wstrb         ),
    .m_axib_wlast   ( axi_wlast         ),
    .m_axib_wvalid  ( axi_wvalid        ),
    .m_axib_wready  ( axi_wready        ),
    .m_axib_bid     ( axi_bid           ),
    .m_axib_bresp   ( axi_bresp         ),
    .m_axib_bvalid  ( axi_bvalid        ),
    .m_axib_bready  ( axi_bready        ),
    .m_axib_arid    ( axi_arid          ),
    .m_axib_araddr  ( axi_araddr        ),
    .m_axib_arlen   ( axi_arlen         ),
    .m_axib_arsize  ( axi_arsize        ),
    .m_axib_arburst ( axi_arburst       ),
    .m_axib_arlock  ( axi_arlock        ),
    .m_axib_arcache ( axi_arcache       ),
    .m_axib_arprot  ( axi_arprot        ),
    .m_axib_arvalid ( axi_arvalid       ),
    .m_axib_arready ( axi_arready       ),
    .m_axib_rid     ( axi_rid           ),
    .m_axib_rdata   ( axi_rdata         ),
    .m_axib_rresp   ( axi_rresp         ),
    .m_axib_rlast   ( axi_rlast         ),
    .m_axib_rvalid  ( axi_rvalid        ),
    .m_axib_rready  ( axi_rready        ),

    /* Bridge registers: not used */
    .s_axil_awaddr  ( '0                ),
    .s_axil_awprot  ( '0                ),
    .s_axil_awvalid ( 1'b0              ),
    .s_axil_awready (                   ),
    .s_axil_wdata   ( '0                ),
    .s_axil_wstrb   ( '0                ),
    .s_axil_wvalid  ( 1'b0              ),
    .s_axil_wready  (                   ),
    .s_axil_bresp   (                   ),
    .s_axil_bvalid  (                   ),
    .s_axil_bready  ( 1'b0              ),
    .s_axil_araddr  ( '0                ),
    .s_axil_arprot  ( '0                ),
    .s_axil_arvalid ( 1'b0              ),
    .s_axil_arready (                   ),
    .s_axil_rdata   (                   ),
    .s_axil_rresp   (                   ),
    .s_axil_rvalid  (                   ),
    .s_axil_rready  ( 1'b0              )
);

axi_bram_ctrl_0 axi_bram_ctrl_u (
    .s_axi_aclk     ( axi_aclk                          ),
    .s_axi_aresetn  ( axi_aresetn                       ),
    .s_axi_awid     ( axi_awid                          ),
    .s_axi_awaddr   ( axi_awaddr[LP_INDEX_WIDTH+7:0]    ),
    .s_axi_awlen    ( axi_awlen                         ),
    .s_axi_awsize   ( axi_awsize                        ),
    .s_axi_awburst  ( axi_awburst                       ),
    .s_axi_awlock   ( axi_awlock                        ),
    .s_axi_awcache  ( axi_awcache                       ),
    .s_axi_awprot   ( axi_awprot                        ),
    .s_axi_awvalid  ( axi_awvalid                       ),
    .s_axi_awready  ( axi_awready                       ),
    .s_axi_wdata    ( axi_wdata                         ),
    .s_axi_wstrb    ( axi_wstrb                         ),
    .s_axi_wlast    ( axi_wlast                         ),
    .s_axi_wvalid   ( axi_wvalid                        ),
    .s_axi_wready   ( axi_wready                        ),
    .s_axi_bid      ( axi_bid                           ),
    .s_axi_bresp    ( axi_bresp                         ),
    .s_axi_bvalid   ( axi_bvalid                        ),
    .s_axi_bready   ( axi_bready                        ),
    .s_axi_arid     ( axi_arid                          ),
    .s_axi_araddr   ( axi_araddr[LP_INDEX_WIDTH+7:0]    ),
    .s_axi_arlen    ( axi_arlen                         ),
    .s_axi_arsize   ( axi_arsize                        ),
    .s_axi_arburst  ( axi_arburst                       ),
    .s_axi_arlock   ( axi_arlock                        ),
    .s_axi_arcache  ( axi_arcache                       ),
    .s_axi_arprot   ( axi_arprot                        ),
    .s_axi_arvalid  ( axi_arvalid                       ),
    .s_axi_arready  ( axi_arready                       ),
    .s_axi_rid      ( axi_rid                           ),
    .s_axi_rdata    ( axi_rdata                         ),
    .s_axi_rresp    ( axi_rresp                         ),
    .s_axi_rlast    ( axi_rlast                         ),
    .s_axi_rvalid   ( axi_rvalid                        ),
    .s_axi_rready   ( axi_rready                        ),
    .bram_rst_a     (                                   ),
    .bram_clk_a     (                                   ),
    .bram_en_a      ( bram_en                           ),
    .bram_we_a      ( bram_we                           ),
    .bram_addr_a    ( bram_addr                         ),
    .bram_wrdata_a  ( bram_wrdata                       ),
    .bram_rddata_a  ( bram_rddata                       )
);

/******************************************************************************/
/* Debug                                                                      */
/******************************************************************************/

always @ ( posedge sysclk ) begin
    r_ready_sync   <= { r_ready_sync[0],   reset_hbm_controller[0] };
    r_link_up_sync <= { r_link_up_sync[0], link_up                 };
end

vio_ctrl_0 vio_ctrl_u (
    .clk        ( sysclk            ),
    .probe_in0  ( r_reset_n_0       ),
    .probe_in1  ( r_reset_n_1       ),
    .probe_in2  ( r_ready_sync[1]   ),      /* controller of channel 0 ready */
    .probe_in3  ( r_link_up_sync[1] ),      /* PCIe link up                  */
    .probe_out0 ( vio_reset         ),
    .probe_out1 ( vio_stack_1_on    )
);

vio_run_0 vio_run_u (
    .clk        ( dfi_clk               ),
    .probe_in0  ( { done[1], done[0] }  ),
    .probe_in1  ( rd_returned_cnt[0]    ),
    .probe_in2  ( rd_returned_cnt[1]    ),
    .probe_in3  ( cycles[0]             ),
    .probe_in4  ( cycles[1]             ),
    .probe_out0 ( start                 ),
    .probe_out1 ( n_requests            )
);

/* Widths and order as in ips/build_ila.tcl */
ila_0 ila_u (
    .clk        ( dfi_clk                                           ),
    .probe0     ( reset_hbm_controller[0]                           ),
    .probe1     ( start                                             ),
    .probe2     ( { done[1], done[0] }                              ),
    .probe3     ( { req_valid_ps1[0], req_valid_ps0[0] }            ),
    .probe4     ( { req_ready_ps1[0], req_ready_ps0[0] }            ),
    .probe5     ( { rd_data_valid_ps1[0], rd_data_valid_ps0[0] }    ),
    .probe6     ( req_request_ps0[0]                                ),
    .probe7     ( req_address_ps0[0]                                ),
    .probe8     ( req_id_ps0[0]                                     ),
    .probe9     ( req_write_data_ps0[0][63:0]                       ),
    .probe10    ( rd_data_req_id_ps0[0]                             ),
    .probe11    ( rd_data_ps0[0][63:0]                              ),
    .probe12    ( req_request_ps1[0]                                ),
    .probe13    ( req_address_ps1[0]                                ),
    .probe14    ( req_id_ps1[0]                                     ),
    .probe15    ( req_write_data_ps1[0][63:0]                       ),
    .probe16    ( rd_data_req_id_ps1[0]                             ),
    .probe17    ( rd_data_ps1[0][63:0]                              )
);

endmodule
