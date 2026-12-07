`timescale 1ps/1ps

// Fixed-latency shift-register timer indicating when a launched write command's
// data transfer becomes due on DFI. Assumes a compile-time constant write
// latency (DELAY >= 0, i.e., tWL >= 2 for PS0 DELAY = tWL - 2 and PS1 DELAY = tWL - 1).
module hbm_write_due #(
    parameter integer DELAY = 2
) (
    input  logic clock_i,
    input  logic reset_ni,
    input  logic launch_i,
    output logic due_o
);
    logic [DELAY:0] valid_q;

    generate
        if (DELAY == 0) begin : gen_delay_zero
            always_ff @(posedge clock_i or negedge reset_ni) begin
                if (!reset_ni) begin
                    valid_q <= 1'b0;
                end else begin
                    valid_q <= launch_i;
                end
            end
        end else begin : gen_delay_shift
            always_ff @(posedge clock_i or negedge reset_ni) begin
                if (!reset_ni) begin
                    valid_q <= '0;
                end else begin
                    valid_q <= {valid_q[DELAY-1:0], launch_i};
                end
            end
        end
    endgenerate

    assign due_o = valid_q[DELAY];
endmodule
