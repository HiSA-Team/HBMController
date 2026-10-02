`timescale 1ps/1ps

`include "hbm_controller.svh"
`include "nmp_accelerator.svh"

/******************************************************************************/
/* NMP TOKEN TABLE (K pass)                                                   */
/*                                                                            */
/* Accumulators for the tokens that have at least one beat in flight. Beats   */
/* of a token arrive in any order and interleaved with other tokens; each one */
/* adds its partial (the sum of 16 aligned products) to the entry of its      */
/* token and sets the bit of its block. When all 8 bits are set the score is  */
/* complete: it goes out through a small queue and the entry is freed.        */
/*                                                                            */
/* The entry is t mod P_NMP_TOK_TABLE_LEN. An entry lives from the first beat */
/* of its token to the last, so the span of open tokens is the issue window   */
/* (2048/d tokens) PLUS what the generator issues while the slowest beat of a */
/* token is still on its way back (~2100/d tokens after a refresh, measured). */
/* LEN = 8192/d covers twice that: see nmp_accelerator.svh. If two different  */
/* tokens ever share an entry the table merges them, one retires with a wrong */
/* score, the other never retires and the K pass deadlocks - the DEBUG checks */
/* below catch it on the spot.                                                */
/*                                                                            */
/* Two input ports (one per PS). Both may hit the same entry in the same      */
/* cycle: the entry then takes both partials. Two different tokens may also   */
/* complete in the same cycle: the queue absorbs it and drains one per cycle. */
/******************************************************************************/

module nmp_token_table (
    input  logic                              clock_i,
    input  logic                              reset_ni,

    input  logic                              clear_i,          /* start of the pass: free all entries   */

    /* Port 0 (PS0) */
    input  logic                              in0_valid_i,
    input  logic [P_NMP_SEQ_WIDTH-1:0]        in0_tok_i,
    input  logic [P_NMP_BLK_IDX_WIDTH-1:0]    in0_blk_i,
    input  logic signed [P_NMP_ACC_W-1:0]     in0_partial_i,

    /* Port 1 (PS1) */
    input  logic                              in1_valid_i,
    input  logic [P_NMP_SEQ_WIDTH-1:0]        in1_tok_i,
    input  logic [P_NMP_BLK_IDX_WIDTH-1:0]    in1_blk_i,
    input  logic signed [P_NMP_ACC_W-1:0]     in1_partial_i,

    /* Completed scores, one per cycle */
    output logic                              score_valid_o,
    output logic [P_NMP_SEQ_WIDTH-1:0]        score_tok_o,
    output logic signed [P_NMP_ACC_W-1:0]     score_acc_o,

    output logic                              queue_overflow_o  /* sticky: a completed score was lost   */
);

localparam LP_QUEUE_LEN   = 4;
localparam LP_QUEUE_WIDTH = $clog2(LP_QUEUE_LEN);

/* Table (packed: entry e at [e*W +: W]) */
logic [P_NMP_TOK_TABLE_LEN*P_NMP_ACC_W-1:0]        r_acc;
logic [P_NMP_TOK_TABLE_LEN*P_NMP_BLK_PER_ROW-1:0]  r_mask;

/* Pipeline registers for the table */
logic [P_NMP_BLK_PER_ROW-1:0]     mask0_r0;
logic [P_NMP_BLK_PER_ROW-1:0]     mask1_r0;

logic [P_NMP_BLK_PER_ROW-1:0]     mask0_r1;
logic [P_NMP_BLK_PER_ROW-1:0]     mask1_r1;

logic [P_NMP_SEQ_WIDTH-1:0]       tok0_r0;
logic signed [P_NMP_ACC_W-1:0]    partial0_r0;

logic [P_NMP_SEQ_WIDTH-1:0]       tok1_r0;
logic signed [P_NMP_ACC_W-1:0]    partial1_r0;

logic signed [P_NMP_ACC_W-1:0]    partial0_r1;
logic signed [P_NMP_ACC_W-1:0]    partial1_r1;

logic [P_NMP_SEQ_WIDTH-1:0]       tok0_r1;
logic [P_NMP_SEQ_WIDTH-1:0]       tok1_r1;

logic valid0_r0;
logic valid1_r0;
logic valid0_r1;
logic valid1_r1;

/* Last write into the table (one cycle behind the write stage), for forwarding */
logic signed [P_NMP_ACC_W-1:0]    partial0_r2;
logic signed [P_NMP_ACC_W-1:0]    partial1_r2;

logic [P_NMP_BLK_PER_ROW-1:0]     mask0_r2;
logic [P_NMP_BLK_PER_ROW-1:0]     mask1_r2;

logic valid0_r2;
logic valid1_r2;
logic done0_r2;
logic done1_r2;

/* Entry selection */
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e0;
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e1;
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e0_r0;
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e1_r0;
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e0_r1;
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e1_r1;
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e0_r2;
logic [P_NMP_TOK_TABLE_WIDTH-1:0]     e1_r2;

logic                                 same;
logic                                 same_r0;
logic                                 same_r1;

logic signed [P_NMP_ACC_W-1:0]        base0_r0;
logic signed [P_NMP_ACC_W-1:0]        base1_r0;

logic [P_NMP_BLK_PER_ROW-1:0]         bit0_r0;
logic [P_NMP_BLK_PER_ROW-1:0]         bit1_r0;

logic                                 done0;
logic                                 done1;

assign e0    = in0_tok_i[P_NMP_TOK_TABLE_WIDTH-1:0];
assign e1    = in1_tok_i[P_NMP_TOK_TABLE_WIDTH-1:0];

assign same  = in0_valid_i & in1_valid_i & ( e0 == e1 );


assign done0 = valid0_r1 & ( mask0_r1 == { P_NMP_BLK_PER_ROW { 1'b1 } } );
assign done1 = valid1_r1 & ~same_r1 & ( mask1_r1 == { P_NMP_BLK_PER_ROW { 1'b1 } } );

/*****************/
/* TABLE UPDATE  */
/*****************/

always @( posedge clock_i or negedge reset_ni ) begin : read_partial
    if ( reset_ni == 1'b0 ) begin
        // Reset mask registers to write with data from the table
        mask0_r0 <= { P_NMP_BLK_PER_ROW {1'b0}};
        mask1_r0 <= { P_NMP_BLK_PER_ROW {1'b0}};

        same_r0   <= 1'b0;

        valid0_r0 <= 1'b0;
        valid1_r0 <= 1'b0;

        tok0_r0     <= '0;
        tok1_r0     <= '0;

        partial0_r0 <= '0;
        partial1_r0 <= '0;

        bit0_r0     <= '0;
        bit1_r0     <= '0;

        base0_r0    <= '0;
        base1_r0    <= '0;

        e0_r0       <= '0;
        e1_r0       <= '0;


    end
    else begin
        if ( in0_valid_i ) begin
            mask0_r0    <= r_mask[e0*P_NMP_BLK_PER_ROW +: P_NMP_BLK_PER_ROW];
            tok0_r0     <= in0_tok_i;
            partial0_r0 <= in0_partial_i;

            bit0_r0     <= P_NMP_BLK_PER_ROW'(1) << in0_blk_i;

            /* A free entry (mask = 0) starts from zero, whatever its old accumulator holds */
            base0_r0     <= ( r_mask[e0*P_NMP_BLK_PER_ROW +: P_NMP_BLK_PER_ROW] == { P_NMP_BLK_PER_ROW { 1'b0 } } ) ? { P_NMP_ACC_W { 1'b0 } } : r_acc [e0*P_NMP_ACC_W       +: P_NMP_ACC_W];

        end
        if ( in1_valid_i ) begin
            mask1_r0    <= r_mask[e1*P_NMP_BLK_PER_ROW +: P_NMP_BLK_PER_ROW];
            tok1_r0     <= in1_tok_i;
            partial1_r0 <= in1_partial_i;

            bit1_r0     <= P_NMP_BLK_PER_ROW'(1) << in1_blk_i;

            /* A free entry (mask = 0) starts from zero, whatever its old accumulator holds */
            base1_r0    <= ( r_mask[e1*P_NMP_BLK_PER_ROW +: P_NMP_BLK_PER_ROW] == { P_NMP_BLK_PER_ROW { 1'b0 } } ) ? { P_NMP_ACC_W { 1'b0 } } : r_acc [e1*P_NMP_ACC_W       +: P_NMP_ACC_W];

        end

        valid0_r0   <= in0_valid_i;
        valid1_r0   <= in1_valid_i;
        same_r0 <= same;
        e0_r0   <= e0;
        e1_r0   <= e1;

    end

end



always @( posedge clock_i or negedge reset_ni ) begin : modify_partial
    if ( reset_ni == 1'b0 ) begin
        partial0_r1 <= '0;
        mask0_r1    <= '0;
        partial1_r1 <= '0;
        mask1_r1    <= '0;
        tok0_r1     <= '0;
        tok1_r1     <= '0;
        same_r1     <= '0;
        e0_r1       <= '0;
        e1_r1       <= '0;
        valid0_r1   <= '0;
        valid1_r1   <= '0;
    end
    else begin

        /* Forwarding. The read done in read_partial does not see the two most recent
           writes into the table:
             _r1  the op now in the write stage (written at the end of this cycle);
             _r2  the op written one cycle ago (written on the same edge that
                  registered this op's read).
           Both ports are checked: the even blocks of a token arrive on PS0 and the odd
           ones on PS1. If the entry matches, start from that value instead of base*_r0;
           _r1 is more recent than _r2 and already contains it, so it wins. A match on
           an op that completed its token (done) means the entry is free again: start
           from zero, as the table would. */
        if ( valid0_r0 ) begin
            if ( valid0_r1 && ( e0_r0 == e0_r1 ) ) begin                        /* PS0 op in the write stage */
                partial0_r1   <= ( done0 ? { P_NMP_ACC_W { 1'b0 } } : partial0_r1 ) + partial0_r0 + ( same_r0 ? partial1_r0 : { P_NMP_ACC_W { 1'b0 } } );
                mask0_r1      <= ( done0 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask0_r1 ) | bit0_r0 | ( same_r0 ? bit1_r0 : { P_NMP_BLK_PER_ROW { 1'b0 } } );
            end
            else if ( valid1_r1 && ~same_r1 && ( e0_r0 == e1_r1 ) ) begin       /* PS1 op in the write stage */
                partial0_r1   <= ( done1 ? { P_NMP_ACC_W { 1'b0 } } : partial1_r1 ) + partial0_r0 + ( same_r0 ? partial1_r0 : { P_NMP_ACC_W { 1'b0 } } );
                mask0_r1      <= ( done1 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask1_r1 ) | bit0_r0 | ( same_r0 ? bit1_r0 : { P_NMP_BLK_PER_ROW { 1'b0 } } );
            end
            else if ( valid0_r2 && ( e0_r0 == e0_r2 ) ) begin                   /* PS0 op written last cycle */
                partial0_r1   <= ( done0_r2 ? { P_NMP_ACC_W { 1'b0 } } : partial0_r2 ) + partial0_r0 + ( same_r0 ? partial1_r0 : { P_NMP_ACC_W { 1'b0 } } );
                mask0_r1      <= ( done0_r2 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask0_r2 ) | bit0_r0 | ( same_r0 ? bit1_r0 : { P_NMP_BLK_PER_ROW { 1'b0 } } );
            end
            else if ( valid1_r2 && ( e0_r0 == e1_r2 ) ) begin                   /* PS1 op written last cycle */
                partial0_r1   <= ( done1_r2 ? { P_NMP_ACC_W { 1'b0 } } : partial1_r2 ) + partial0_r0 + ( same_r0 ? partial1_r0 : { P_NMP_ACC_W { 1'b0 } } );
                mask0_r1      <= ( done1_r2 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask1_r2 ) | bit0_r0 | ( same_r0 ? bit1_r0 : { P_NMP_BLK_PER_ROW { 1'b0 } } );
            end
            else begin                                                          /* the table is up to date */
                partial0_r1   <= base0_r0 + partial0_r0 + ( same_r0 ? partial1_r0 : { P_NMP_ACC_W { 1'b0 } } );
                mask0_r1      <= mask0_r0 | bit0_r0 | ( same_r0 ? bit1_r0 : { P_NMP_BLK_PER_ROW { 1'b0 } } );
            end
        end

        if ( valid1_r0 && ~same_r0 ) begin
            if ( valid0_r1 && ( e1_r0 == e0_r1 ) ) begin                        /* PS0 op in the write stage */
                partial1_r1   <= ( done0 ? { P_NMP_ACC_W { 1'b0 } } : partial0_r1 ) + partial1_r0;
                mask1_r1      <= ( done0 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask0_r1 ) | bit1_r0;
            end
            else if ( valid1_r1 && ~same_r1 && ( e1_r0 == e1_r1 ) ) begin       /* PS1 op in the write stage */
                partial1_r1   <= ( done1 ? { P_NMP_ACC_W { 1'b0 } } : partial1_r1 ) + partial1_r0;
                mask1_r1      <= ( done1 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask1_r1 ) | bit1_r0;
            end
            else if ( valid0_r2 && ( e1_r0 == e0_r2 ) ) begin                   /* PS0 op written last cycle */
                partial1_r1   <= ( done0_r2 ? { P_NMP_ACC_W { 1'b0 } } : partial0_r2 ) + partial1_r0;
                mask1_r1      <= ( done0_r2 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask0_r2 ) | bit1_r0;
            end
            else if ( valid1_r2 && ( e1_r0 == e1_r2 ) ) begin                   /* PS1 op written last cycle */
                partial1_r1   <= ( done1_r2 ? { P_NMP_ACC_W { 1'b0 } } : partial1_r2 ) + partial1_r0;
                mask1_r1      <= ( done1_r2 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask1_r2 ) | bit1_r0;
            end
            else begin                                                          /* the table is up to date */
                partial1_r1   <= base1_r0 + partial1_r0;
                mask1_r1      <= mask1_r0 | bit1_r0;
            end
        end

        tok0_r1 <= tok0_r0;
        tok1_r1 <= tok1_r0;
        same_r1 <= same_r0;
        e0_r1   <= e0_r0;
        e1_r1   <= e1_r0;
        valid0_r1 <= valid0_r0;
        valid1_r1 <= valid1_r0;
    end

end


always @( posedge clock_i or negedge reset_ni ) begin : write_partial
    if ( reset_ni == 1'b0 ) begin
        r_acc  <= { P_NMP_TOK_TABLE_LEN*P_NMP_ACC_W { 1'b0 } };
        r_mask <= { P_NMP_TOK_TABLE_LEN*P_NMP_BLK_PER_ROW { 1'b0 } };

        partial0_r2 <= '0;
        mask0_r2    <= '0;
        e0_r2       <= '0;
        valid0_r2   <= '0;
        done0_r2    <= '0;
        partial1_r2 <= '0;
        mask1_r2    <= '0;
        e1_r2       <= '0;
        valid1_r2   <= '0;
        done1_r2    <= '0;
    end
    else begin
        if ( clear_i ) begin
            r_mask <= { P_NMP_TOK_TABLE_LEN*P_NMP_BLK_PER_ROW { 1'b0 } };
        end
        else begin
            if ( valid0_r1 ) begin
                r_acc [e0_r1*P_NMP_ACC_W       +: P_NMP_ACC_W]       <= partial0_r1;
                r_mask[e0_r1*P_NMP_BLK_PER_ROW +: P_NMP_BLK_PER_ROW] <= done0 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask0_r1;   /* complete: free the entry */
            end
            if ( valid1_r1 && ~same_r1 ) begin
                r_acc [e1_r1*P_NMP_ACC_W       +: P_NMP_ACC_W]       <= partial1_r1;
                r_mask[e1_r1*P_NMP_BLK_PER_ROW +: P_NMP_BLK_PER_ROW] <= done1 ? { P_NMP_BLK_PER_ROW { 1'b0 } } : mask1_r1;
            end

        end

        /* What is written this cycle is still invisible to the read of the op now in
           read_partial: keep it one more cycle for the forwarding in modify_partial */
        partial0_r2 <= partial0_r1;
        mask0_r2    <= mask0_r1;
        e0_r2       <= e0_r1;
        valid0_r2   <= valid0_r1;
        done0_r2    <= done0;

        partial1_r2 <= partial1_r1;
        mask1_r2    <= mask1_r1;
        e1_r2       <= e1_r1;
        valid1_r2   <= valid1_r1 & ~same_r1;        /* PS1 wrote only if it was not merged into PS0 */
        done1_r2    <= done1;

    end
end


/*******************************/
/* COMPLETED SCORE QUEUE       */
/*******************************/
logic [LP_QUEUE_LEN*P_NMP_SEQ_WIDTH-1:0]  q_tok;                       /* packed: slot k at [k*W +: W] */
logic [LP_QUEUE_LEN*P_NMP_ACC_W-1:0]      q_acc;
logic [LP_QUEUE_WIDTH-1:0]            q_head_p1;
logic [LP_QUEUE_WIDTH-1:0]            q_head;                             /* next slot to write */
logic [LP_QUEUE_WIDTH-1:0]            q_tail;                             /* next slot to read  */
logic [LP_QUEUE_WIDTH:0]              q_cnt;
logic [1:0]                           n_push;
logic                                 pop;

assign n_push    = { 1'b0, done0 } + { 1'b0, done1 };
assign pop       = ( q_cnt != { (LP_QUEUE_WIDTH+1) { 1'b0 } } );
assign q_head_p1 = q_head + 1'b1;

always @ ( posedge clock_i or negedge reset_ni ) begin
    if ( reset_ni == 1'b0 ) begin
        q_head           <= { LP_QUEUE_WIDTH { 1'b0 } };
        q_tail           <= { LP_QUEUE_WIDTH { 1'b0 } };
        q_cnt            <= { (LP_QUEUE_WIDTH+1) { 1'b0 } };
        score_valid_o    <= 1'b0;
        score_tok_o      <= { P_NMP_SEQ_WIDTH { 1'b0 } };
        score_acc_o      <= { P_NMP_ACC_W { 1'b0 } };
        queue_overflow_o <= 1'b0;
        q_tok            <= { LP_QUEUE_LEN*P_NMP_SEQ_WIDTH { 1'b0 } };
        q_acc            <= { LP_QUEUE_LEN*P_NMP_ACC_W { 1'b0 } };
    end
    else begin
        score_valid_o <= 1'b0;
        if ( clear_i ) begin
            q_head <= { LP_QUEUE_WIDTH { 1'b0 } };
            q_tail <= { LP_QUEUE_WIDTH { 1'b0 } };
            q_cnt  <= { (LP_QUEUE_WIDTH+1) { 1'b0 } };
        end
        else begin
            /* push up to two completed scores */
            if ( done0 && done1 ) begin
                q_tok[q_head    * P_NMP_SEQ_WIDTH +: P_NMP_SEQ_WIDTH] <= tok0_r1;
                q_acc[q_head    * P_NMP_ACC_W     +: P_NMP_ACC_W]     <= partial0_r1;
                q_tok[q_head_p1 * P_NMP_SEQ_WIDTH +: P_NMP_SEQ_WIDTH] <= tok1_r1;
                q_acc[q_head_p1 * P_NMP_ACC_W     +: P_NMP_ACC_W]     <= partial1_r1;
                q_head <= q_head + 2'd2;
            end
            else if ( done0 ) begin
                q_tok[q_head * P_NMP_SEQ_WIDTH +: P_NMP_SEQ_WIDTH] <= tok0_r1;
                q_acc[q_head * P_NMP_ACC_W     +: P_NMP_ACC_W]     <= partial0_r1;
                q_head <= q_head + 1'b1;
            end
            else if ( done1 ) begin
                q_tok[q_head * P_NMP_SEQ_WIDTH +: P_NMP_SEQ_WIDTH] <= tok1_r1;
                q_acc[q_head * P_NMP_ACC_W     +: P_NMP_ACC_W]     <= partial1_r1;
                q_head <= q_head + 1'b1;
            end
            /* pop one per cycle */
            if ( pop ) begin
                score_valid_o <= 1'b1;
                score_tok_o   <= q_tok[q_tail * P_NMP_SEQ_WIDTH +: P_NMP_SEQ_WIDTH];
                score_acc_o   <= q_acc[q_tail * P_NMP_ACC_W     +: P_NMP_ACC_W];
                q_tail        <= q_tail + 1'b1;
            end
            q_cnt <= q_cnt + { { (LP_QUEUE_WIDTH-1) { 1'b0 } }, n_push } - { { LP_QUEUE_WIDTH { 1'b0 } }, pop };
            if ( q_cnt + { { (LP_QUEUE_WIDTH-1) { 1'b0 } }, n_push } - { { LP_QUEUE_WIDTH { 1'b0 } }, pop } > LP_QUEUE_LEN ) begin
                queue_overflow_o <= 1'b1;
            end
        end
    end
end

`ifdef DEBUG
/* Entry aliasing probe (2026-09-16).
   The entry is t mod P_NMP_TOK_TABLE_LEN, and the header of this file argues
   that the tokens in flight span at most 18 consecutive values so 32 entries
   never collide. That argument is about ISSUE order. What actually matters is
   COMPLETION order: a beat stuck behind a row activation can belong to a token
   far behind the one the engine has already moved on to. Any address mapping
   that spreads accesses across more rows widens that span.

   dbg_tok remembers which token owns each occupied entry, so we can see the
   aliasing directly instead of inferring it from wrong scores, and we can size
   the table from a measured number.
   DEBUG only: nothing here is synthesised. */
logic [P_NMP_SEQ_WIDTH-1:0]  dbg_tok  [P_NMP_TOK_TABLE_LEN];
logic [P_NMP_TOK_TABLE_LEN-1:0] dbg_occ;
int unsigned                 dbg_alias_n;
int unsigned                 dbg_span_max;

/* Shadow of the block masks, updated when a beat ARRIVES (read stage). The
   table's r_mask is written two cycles later (write stage), so checking it at
   arrival would miss a block received twice inside the pipeline window. */
logic [P_NMP_BLK_PER_ROW-1:0] dbg_mask [P_NMP_TOK_TABLE_LEN];

function automatic void dbg_check(input logic v,
                                  input logic [P_NMP_SEQ_WIDTH-1:0] tok,
                                  input logic [P_NMP_TOK_TABLE_WIDTH-1:0] e,
                                  input int unsigned ps);
    int unsigned d;
    if ( !v ) return;
    if ( dbg_occ[e] && dbg_tok[e] != tok ) begin
        d = ( tok > dbg_tok[e] ) ? ( tok - dbg_tok[e] ) : ( dbg_tok[e] - tok );
        dbg_alias_n++;
        if ( d > dbg_span_max ) dbg_span_max = d;
        if ( dbg_alias_n <= 10 )
            $display("[ NMP TABLE ]: ALIAS entry %0d: token %0d arrived while token %0d still open (distance %0d, PS%0d) at %0t",
                     e, tok, dbg_tok[e], d, ps, $time);
        if ( dbg_alias_n == 10 )
            $display("[ NMP TABLE ]: further aliasing not printed; total and worst distance reported at the end");
    end
    dbg_tok[e] = tok;
    dbg_occ[e] = 1'b1;
endfunction

always @ ( posedge clock_i ) begin
    if ( reset_ni != 1'b1 || clear_i ) begin
        dbg_occ = '0;
        for ( int i = 0; i < P_NMP_TOK_TABLE_LEN; i++ ) dbg_mask[i] = '0;
    end
    else begin
        if ( in0_valid_i && dbg_mask[e0][in0_blk_i] ) begin
            $display("[ NMP TABLE ]: ERROR PS0 block %0d of token %0d received twice at %0t", in0_blk_i, in0_tok_i, $time);
        end
        if ( in0_valid_i ) dbg_mask[e0][in0_blk_i] = 1'b1;
        if ( in1_valid_i && dbg_mask[e1][in1_blk_i] ) begin
            $display("[ NMP TABLE ]: ERROR PS1 block %0d of token %0d received twice at %0t", in1_blk_i, in1_tok_i, $time);
        end
        if ( in1_valid_i ) dbg_mask[e1][in1_blk_i] = 1'b1;
        if ( reset_ni == 1'b1 && same && ( in0_tok_i != in1_tok_i ) ) begin
            $display("[ NMP TABLE ]: ERROR entry %0d: tokens %0d (PS0) and %0d (PS1) merged in the same cycle at %0t - table too small",
                     e0, in0_tok_i, in1_tok_i, $time);
        end
        dbg_check( in0_valid_i, in0_tok_i, e0, 0 );
        dbg_check( in1_valid_i & ~same, in1_tok_i, e1, 1 );
        /* All blocks seen: the token is complete and its entry is free from the next
           cycle on. The table writes the free mask two cycles later, but the
           forwarding in modify_partial already treats a completed entry as free
           (done -> start from zero), so the entry lifetime is the same as before
           the pipeline: from the first block that arrives to the last one. */
        if ( in0_valid_i && ( &dbg_mask[e0] ) ) begin
            dbg_mask[e0] = '0;
            dbg_occ[e0]  = 1'b0;
        end
        if ( in1_valid_i && ( &dbg_mask[e1] ) ) begin
            dbg_mask[e1] = '0;
            dbg_occ[e1]  = 1'b0;
        end
    end
end

final begin
    $display("[ NMP TABLE ]: entry aliasing: %0d events, worst token distance %0d (table has %0d entries)",
             dbg_alias_n, dbg_span_max, P_NMP_TOK_TABLE_LEN);
end
`endif

endmodule
