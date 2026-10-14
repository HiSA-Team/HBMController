`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/******************************************************************************/
/* NMP SCALE BUFFER, MXINT8 (one per engine, two pseudo-channels)             */
/*                                                                            */
/* Holds the block scales of the windows that the address generator has       */
/* read ahead, one burst per PS. Each PS has P_NMP_MX_SLOTS slots, and window */
/* w of a pass lives in slot w mod P_NMP_MX_SLOTS. A slot holds one scale     */
/* beat (32 E8M0 codes, the 32 blocks of the window on that PS) and a mask of */
/* the codes already used.                                                    */
/*                                                                            */
/*   write  : a scale beat returns; the slot takes the 32 codes, arrived = 1, */
/*            mask = 0                                                        */
/*   read   : a data beat is accepted; its code is read out (combinational)   */
/*            and its bit in the mask is set                                  */
/*   release: the read that completes the mask frees the slot (arrived = 0)   */
/*            and pulses release_o for that slot, so the generator can read   */
/*            the next window into it                                         */
/*                                                                            */
/* The generator asks for the data of a window only after its slot has        */
/* arrived, and asks for a new window only in a released slot, so a read      */
/* always finds its code and a write never hits a slot in use. A window that  */
/* is not full (the end of a pass) is never released: clear_i, at the start   */
/* of every job of the generator, empties all the slots.                      */
/*                                                                            */
/* The codes have no reset and are written once per slot and read by          */
/* address, so they map on distributed RAM (LUTRAM); the state bits (arrived, */
/* mask) are flops.                                                           */
/******************************************************************************/

module nmp_scale_buffer_mxint8 (
    input  logic                                   clock_i,
    input  logic                                   reset_ni,
    input  logic                                   clear_i,

    /* Scale beats, per PS */
    input  logic                                   wr_valid_ps0_i,
    input  logic [P_NMP_MX_SLOT_WIDTH-1:0]         wr_slot_ps0_i,
    input  logic [P_DATA_WIDTH-1:0]                wr_data_ps0_i,
    input  logic                                   wr_valid_ps1_i,
    input  logic [P_NMP_MX_SLOT_WIDTH-1:0]         wr_slot_ps1_i,
    input  logic [P_DATA_WIDTH-1:0]                wr_data_ps1_i,

    /* Data beats, per PS: slot of the window and position in the window */
    input  logic                                   rd_valid_ps0_i,
    input  logic [P_NMP_MX_SLOT_WIDTH-1:0]         rd_slot_ps0_i,
    input  logic [P_NMP_MX_WIN_WIDTH-1:0]          rd_pos_ps0_i,
    output logic [P_NMP_MX_SCALE_W-1:0]            rd_scale_ps0_o,
    input  logic                                   rd_valid_ps1_i,
    input  logic [P_NMP_MX_SLOT_WIDTH-1:0]         rd_slot_ps1_i,
    input  logic [P_NMP_MX_WIN_WIDTH-1:0]          rd_pos_ps1_i,
    output logic [P_NMP_MX_SCALE_W-1:0]            rd_scale_ps1_o,

    /* Slot state, per PS */
    output logic [P_NMP_MX_SLOTS-1:0]              arrived_ps0_o,
    output logic [P_NMP_MX_SLOTS-1:0]              arrived_ps1_o,
    output logic [P_NMP_MX_SLOTS-1:0]              release_ps0_o,    /* one cycle pulse per freed slot */
    output logic [P_NMP_MX_SLOTS-1:0]              release_ps1_o
);

logic [P_DATA_WIDTH-1:0]           r_codes   [2][P_NMP_MX_SLOTS];
logic [P_NMP_MX_WIN-1:0]           r_used    [2][P_NMP_MX_SLOTS];
logic [P_NMP_MX_SLOTS-1:0]         r_arrived [2];
logic [P_NMP_MX_SLOTS-1:0]         r_release [2];

logic                              wr_valid [2];
logic [P_NMP_MX_SLOT_WIDTH-1:0]    wr_slot  [2];
logic [P_DATA_WIDTH-1:0]           wr_data  [2];
logic                              rd_valid [2];
logic [P_NMP_MX_SLOT_WIDTH-1:0]    rd_slot  [2];
logic [P_NMP_MX_WIN_WIDTH-1:0]     rd_pos   [2];
logic [P_NMP_MX_SCALE_W-1:0]       rd_scale [2];

assign wr_valid[0] = wr_valid_ps0_i;   assign wr_valid[1] = wr_valid_ps1_i;
assign wr_slot[0]  = wr_slot_ps0_i;    assign wr_slot[1]  = wr_slot_ps1_i;
assign wr_data[0]  = wr_data_ps0_i;    assign wr_data[1]  = wr_data_ps1_i;
assign rd_valid[0] = rd_valid_ps0_i;   assign rd_valid[1] = rd_valid_ps1_i;
assign rd_slot[0]  = rd_slot_ps0_i;    assign rd_slot[1]  = rd_slot_ps1_i;
assign rd_pos[0]   = rd_pos_ps0_i;     assign rd_pos[1]   = rd_pos_ps1_i;

assign rd_scale_ps0_o = rd_scale[0];
assign rd_scale_ps1_o = rd_scale[1];
assign arrived_ps0_o  = r_arrived[0];
assign arrived_ps1_o  = r_arrived[1];
assign release_ps0_o  = r_release[0];
assign release_ps1_o  = r_release[1];

genvar p;
generate
    for ( p = 0; p < 2; p = p + 1 ) begin : g_ps

        /* Codes: written by slot, read by slot then byte (no reset: LUTRAM) */
        always @ ( posedge clock_i ) begin
            if ( wr_valid[p] ) begin
                r_codes[p][wr_slot[p]] <= wr_data[p];
            end
        end

        assign rd_scale[p] = r_codes[p][rd_slot[p]][rd_pos[p]*P_NMP_MX_SCALE_W +: P_NMP_MX_SCALE_W];

        always @ ( posedge clock_i or negedge reset_ni ) begin
            if ( reset_ni == 1'b0 ) begin
                for ( integer s = 0; s < P_NMP_MX_SLOTS; s = s + 1 ) begin
                    r_used[p][s]  <= { P_NMP_MX_WIN { 1'b0 } };
                end
                r_arrived[p] <= { P_NMP_MX_SLOTS { 1'b0 } };
                r_release[p] <= { P_NMP_MX_SLOTS { 1'b0 } };
            end
            else begin
                r_release[p] <= { P_NMP_MX_SLOTS { 1'b0 } };
                if ( clear_i ) begin
                    for ( integer s = 0; s < P_NMP_MX_SLOTS; s = s + 1 ) begin
                        r_used[p][s] <= { P_NMP_MX_WIN { 1'b0 } };
                    end
                    r_arrived[p] <= { P_NMP_MX_SLOTS { 1'b0 } };
                end
                else begin
                    if ( wr_valid[p] ) begin
                        r_used[p][wr_slot[p]]    <= { P_NMP_MX_WIN { 1'b0 } };
                        r_arrived[p][wr_slot[p]] <= 1'b1;
                    end
                    if ( rd_valid[p] ) begin
                        if ( ( r_used[p][rd_slot[p]] | ( P_NMP_MX_WIN'(1) << rd_pos[p] ) ) == { P_NMP_MX_WIN { 1'b1 } } ) begin
                            r_used[p][rd_slot[p]]    <= { P_NMP_MX_WIN { 1'b0 } };
                            r_arrived[p][rd_slot[p]] <= 1'b0;
                            r_release[p][rd_slot[p]] <= 1'b1;
                        end
                        else begin
                            r_used[p][rd_slot[p]][rd_pos[p]] <= 1'b1;
                        end
                    end
                end
            end
        end

    end
endgenerate

`ifdef DEBUG
always @ ( posedge clock_i ) begin
    if ( reset_ni == 1'b1 && !clear_i ) begin
        if ( rd_valid[0] && !r_arrived[0][rd_slot[0]] ) $display("[ NMP SCALE ]: ERROR PS0 data beat on slot %0d not arrived at %0t", rd_slot[0], $time);
        if ( rd_valid[1] && !r_arrived[1][rd_slot[1]] ) $display("[ NMP SCALE ]: ERROR PS1 data beat on slot %0d not arrived at %0t", rd_slot[1], $time);
        if ( wr_valid[0] &&  r_arrived[0][wr_slot[0]] ) $display("[ NMP SCALE ]: ERROR PS0 scale beat on busy slot %0d at %0t", wr_slot[0], $time);
        if ( wr_valid[1] &&  r_arrived[1][wr_slot[1]] ) $display("[ NMP SCALE ]: ERROR PS1 scale beat on busy slot %0d at %0t", wr_slot[1], $time);
    end
end
`endif

endmodule
