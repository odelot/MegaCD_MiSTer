// RetroAchievements RAM Mirror for MegaCD/SegaCD — Option C  (v0x01)
//
// Each VBlank, reads a list of specific addresses from DDRAM (written by ARM),
// fetches byte values from SDRAM (68K Work RAM + MCD PRG RAM), and writes
// them back to DDRAM.
//
// MegaCD memory map for rcheevos:
//   0x00000-0x0FFFF : 68K Work RAM (64KB, in SDRAM bank 1)
//   0x10000-0x8FFFF : MCD PRG RAM  (512KB, in SDRAM bank 0)
//   0x90000-0xAFFFF : CD Word RAM   (128KB, BRAM port B in MCD.vhd)
//   0xB0000+        : returns 0
//
// DDRAM Layout (at DDRAM_BASE, ARM phys 0x3D000000):
//   [0x00000] Header:   magic(32) + 0(8) + flags(8) + 0(16)
//   [0x00008] Frame:    frame_counter(32) + 0(32)
//
//   [0x40000] AddrReq:  addr_count(32) + request_id(32)       (ARM -> FPGA)
//   [0x40008] Addrs:    addr[0](32) + addr[1](32), ...        (2 per 64-bit word)
//
//   [0x48000] ValResp:  response_id(32) + response_frame(32)  (FPGA -> ARM)
//   [0x48008] Values:   val[0..7](8b each), val[8..15], ...   (8 per 64-bit word)

module ra_ram_mirror_mcd #(
parameter [28:0] DDRAM_BASE = 29'h07A00000  // ARM phys 0x3D000000 >> 3
)(
input             clk,           // clk_sys (~54 MHz)
input             reset,
input             vblank,

// SDRAM read-only channel (active-high edge-triggered, matching sdram.sv)
output reg [24:1] sdram_addr,    // SDRAM address (24-bit word address)
output reg        sdram_rd,      // read request (rising edge triggers read)
input      [15:0] sdram_dout,    // read data (valid when busy falls)
input             sdram_busy,    // channel busy

// MCD PRG RAM bank select (from status register)
input             mcd_bank23,

// CD Word RAM read port (both banks, same word index)
output reg [15:0] wordram_addr,
input      [15:0] wordram0_dout,
input      [15:0] wordram1_dout,    // 1 = banks 2&3, 0 = banks 0&1

// DDRAM write interface (toggle req/ack)
output reg [28:0] ddram_wr_addr,
output reg [63:0] ddram_wr_din,
output reg  [7:0] ddram_wr_be,
output reg        ddram_wr_req,
input             ddram_wr_ack,

// DDRAM read interface (toggle req/ack)
output reg [28:0] ddram_rd_addr,
output reg        ddram_rd_req,
input             ddram_rd_ack,
input      [63:0] ddram_rd_dout,

// Status
output reg        active,
output reg [31:0] dbg_frame_counter
);

// ======================================================================
// Constants
// ======================================================================
localparam [28:0] ADDRLIST_BASE = DDRAM_BASE + 29'h8000;  // byte offset 0x40000 / 8
localparam [28:0] VALCACHE_BASE = DDRAM_BASE + 29'h9000;  // byte offset 0x48000 / 8
localparam [31:0] WRAM_LIMIT    = 32'h10000;              // 64KB boundary (68K Work RAM)
localparam [31:0] PRG_LIMIT     = 32'h90000;              // end of PRG RAM region
localparam [31:0] WORDRAM_LIMIT = 32'hB0000;              // end of Word RAM region

// Version published in the DDRAM header (major<<8 | minor). Informational; the
// ARM logs it so a report always names the bitstream that produced it.
localparam [15:0] CORE_VERSION  = 16'h0103;   // 1.3 — hardcore officially supported (1.2: CD Word RAM mapped)

// Genesis Plus GX backs the rcheevos "CD WORD RAM" region with word_ram_2M,
// which it hands to the 68K memory map directly -- so it is byte-swapped on a
// little-endian host exactly like work_ram, and the addr[0] convention below
// matches what the SDRAM path already does.
//
// In 2M mode the 256KB Word RAM interleaves consecutive words between the two
// 128KB banks; word_ram_switch() in scd.c spells it out as
// "*ptr2++ = *ptr1++; *ptr3++ = *ptr1++;". rcheevos only maps the first 128KB,
// so bank = offset[1], index within the bank = offset >> 2.
wire [16:0] wordram_off = cur_addr - PRG_LIMIT;
localparam [12:0] MAX_ADDRS     = 13'd4096;

// Realtime query mailbox (see ra_ramread.h)
localparam [28:0] QUERY_CTRL_ADDR = DDRAM_BASE + 29'hA000;  // byte offset 0x50000 / 8
localparam [28:0] QUERY_REQ_BASE  = DDRAM_BASE + 29'hA001;  // byte offset 0x50008 / 8
localparam [28:0] QUERY_RESP_BASE = DDRAM_BASE + 29'hA011;  // byte offset 0x50088 / 8
localparam [28:0] ARM_CFG_ADDR    = DDRAM_BASE + 29'd8;     // byte offset 0x40

// ======================================================================
// Clock domain crossing synchronizers for DDRAM ack (running on clk_ram)
// ======================================================================
reg dwr_ack_s1, dwr_ack_s2;
reg drd_ack_s1, drd_ack_s2;
always @(posedge clk) begin
dwr_ack_s1 <= ddram_wr_ack; dwr_ack_s2 <= dwr_ack_s1;
drd_ack_s1 <= ddram_rd_ack; drd_ack_s2 <= drd_ack_s1;
end

// ======================================================================
// VBlank edge detection (with input synchronizer for clk domain crossing)
// ======================================================================
reg vblank_s1, vblank_s2, vblank_prev;
wire vblank_rising = vblank_s2 & ~vblank_prev;
always @(posedge clk) begin
	vblank_s1 <= vblank;
	vblank_s2 <= vblank_s1;
	vblank_prev <= vblank_s2;
end

// Sticky pending flag so the 1-cycle vblank pulse is not lost while the FSM
// is busy answering a realtime query.
reg vblank_pending;
always @(posedge clk) begin
	if (reset) vblank_pending <= 1'b0;
	else if (vblank_rising) vblank_pending <= 1'b1;
	else if (state == S_IDLE && vblank_pending) vblank_pending <= 1'b0;
end

// ======================================================================
// State machine
// ======================================================================
localparam S_IDLE        = 5'd0;
localparam S_DD_WR_WAIT  = 5'd1;
localparam S_DD_RD_WAIT  = 5'd2;
localparam S_READ_HDR    = 5'd3;
localparam S_PARSE_HDR   = 5'd4;
localparam S_READ_PAIR   = 5'd5;
localparam S_PARSE_ADDR  = 5'd6;
localparam S_DISPATCH    = 5'd7;
localparam S_SDRAM_REQ   = 5'd8;   // Issue SDRAM read
localparam S_SDRAM_WAIT  = 5'd9;   // Wait for SDRAM busy to assert
localparam S_SDRAM_DONE  = 5'd10;  // Wait for SDRAM busy to deassert
localparam S_STORE_VAL   = 5'd11;
localparam S_FLUSH_BUF   = 5'd12;
localparam S_WRITE_RESP  = 5'd13;
localparam S_WR_HDR0     = 5'd14;
localparam S_WR_HDR1     = 5'd15;
localparam S_WR_DBG      = 5'd16;
// Realtime query states (v2)
localparam S_RD_ARMCFG    = 5'd17;
localparam S_PARSE_ARMCFG = 5'd18;
localparam S_QRY_PARSE    = 5'd19;
localparam S_QRY_RD_REQ   = 5'd20;
localparam S_QRY_SETUP    = 5'd21;
localparam S_QRY_WR_RESP  = 5'd22;
localparam S_QRY_WR_CTRL  = 5'd23;
localparam S_WORDRAM_W1   = 5'd24;  // BRAM address register latches
localparam S_WORDRAM_W2   = 5'd25;  // q_b valid, pick bank + byte

reg [4:0]  state;
reg [4:0]  return_state;

reg [31:0] frame_counter;
always @(posedge clk) dbg_frame_counter <= frame_counter;

reg [63:0] rd_data;
reg [31:0] req_count;
reg [31:0] req_id;
reg [12:0] addr_idx;
reg [63:0] addr_word;
reg [31:0] cur_addr;
reg [63:0] collect_buf;
reg  [3:0] collect_cnt;
reg [12:0] val_word_idx;
reg  [7:0] fetch_byte;

// Debug counters
reg [15:0] dbg_ok_cnt;
reg [15:0] dbg_oob_cnt;
reg  [7:0] dbg_dispatch_cnt;
reg [15:0] dbg_first_sdram;  // First SDRAM read result for debug
reg        dbg_first_captured;

// Realtime query registers
reg        rtquery_armed;
reg [10:0] qry_poll_timer;
reg  [7:0] qry_last_seen_seq;
reg  [7:0] qry_request_seq;
reg  [7:0] qry_num;
reg  [3:0] qry_idx;
reg [31:0] qry_value;
reg  [2:0] qry_byte_idx;
reg  [2:0] qry_num_bytes;
reg        qry_mode;

// ======================================================================
// SDRAM address computation
// ======================================================================
// 68K Work RAM: SDRAM addr = {9'b010000000, byte_addr[15:1]}
// MCD PRG RAM:  SDRAM addr = {bank_prefix[5:0], prg_word_addr[17:0]}
//   prg_word_addr = (cur_addr - 0x10000) >> 1 = cur_addr[18:1] - 0x8000

reg [24:1] computed_sdram_addr;
always @(*) begin
if (cur_addr < WRAM_LIMIT) begin
// 68K Work RAM in SDRAM bank 1
computed_sdram_addr = {9'b010000000, cur_addr[15:1]};
end else begin
// MCD PRG RAM in SDRAM bank 0
computed_sdram_addr = {(mcd_bank23 ? 6'b100000 : 6'b011111), cur_addr[18:1] - 18'h8000};
end
end

// ======================================================================
// Main state machine
// ======================================================================
always @(posedge clk) begin
if (reset) begin
state         <= S_IDLE;
active        <= 1'b0;
frame_counter <= 32'd0;
ddram_wr_req  <= dwr_ack_s2;
ddram_rd_req  <= drd_ack_s2;
sdram_rd      <= 1'b0;
rtquery_armed     <= 1'b0;
qry_poll_timer    <= 11'd0;
qry_last_seen_seq <= 8'd0;
qry_mode          <= 1'b0;
end
else begin

// sdram_rd managed explicitly per state

case (state)
S_IDLE: begin
qry_mode <= 1'b0;
if (vblank_pending) begin
qry_poll_timer   <= 11'd0;
dbg_ok_cnt       <= 16'd0;
dbg_oob_cnt      <= 16'd0;
dbg_dispatch_cnt <= 8'd0;
dbg_first_captured <= 1'b0;
// Write header with busy=1
ddram_wr_addr <= DDRAM_BASE;
ddram_wr_din  <= {CORE_VERSION, 8'h01, 8'd0, 32'h52414348};
ddram_wr_be   <= 8'hFF;
ddram_wr_req  <= ~ddram_wr_req;
return_state  <= S_READ_HDR;
state         <= S_DD_WR_WAIT;
end
else if (qry_poll_timer < 11'd2000) begin
// Rate limit query polling (~37us at 54MHz)
qry_poll_timer <= qry_poll_timer + 11'd1;
end
else if (rtquery_armed) begin
qry_poll_timer <= 11'd0;
ddram_rd_addr  <= QUERY_CTRL_ADDR;
ddram_rd_req   <= ~ddram_rd_req;
return_state   <= S_QRY_PARSE;
state          <= S_DD_RD_WAIT;
end
else begin
qry_poll_timer <= 11'd0;
end
end

S_DD_WR_WAIT: begin
if (ddram_wr_req == dwr_ack_s2)
state <= return_state;
end

S_DD_RD_WAIT: begin
if (ddram_rd_req == drd_ack_s2) begin
rd_data <= ddram_rd_dout;
state   <= return_state;
end
end

S_READ_HDR: begin
ddram_rd_addr <= ADDRLIST_BASE;
ddram_rd_req  <= ~ddram_rd_req;
return_state  <= S_PARSE_HDR;
state         <= S_DD_RD_WAIT;
end

S_PARSE_HDR: begin
if (rd_data[31:0] == 32'd0) begin
req_count <= 32'd0;
state     <= S_WRITE_RESP;
end else begin
req_count    <= (rd_data[31:0] > {19'd0, MAX_ADDRS}) ?
                 {19'd0, MAX_ADDRS} : rd_data[31:0];
req_id       <= rd_data[63:32];
addr_idx     <= 13'd0;
collect_cnt  <= 4'd0;
collect_buf  <= 64'd0;
val_word_idx <= 13'd0;
state        <= S_READ_PAIR;
end
end

S_READ_PAIR: begin
ddram_rd_addr <= ADDRLIST_BASE + 29'd1 + {16'd0, addr_idx[12:1]};
ddram_rd_req  <= ~ddram_rd_req;
return_state  <= S_PARSE_ADDR;
state         <= S_DD_RD_WAIT;
end

S_PARSE_ADDR: begin
if (!addr_idx[0]) begin
cur_addr  <= rd_data[31:0];
addr_word <= rd_data;
end else begin
cur_addr <= addr_word[63:32];
end
state <= S_DISPATCH;
end

S_DISPATCH: begin
dbg_dispatch_cnt <= dbg_dispatch_cnt + 8'd1;
if (cur_addr < PRG_LIMIT) begin
dbg_ok_cnt <= dbg_ok_cnt + 16'd1;
state      <= S_SDRAM_REQ;
end else if (cur_addr < WORDRAM_LIMIT) begin
dbg_ok_cnt   <= dbg_ok_cnt + 16'd1;
wordram_addr <= {1'b0, wordram_off[16:2]};
state        <= S_WORDRAM_W1;
end else begin
fetch_byte <= 8'd0;
dbg_oob_cnt <= dbg_oob_cnt + 16'd1;
state       <= S_STORE_VAL;
end
end

// Word RAM: altsyncram registers the port B address on the mirror's clock,
// output is unregistered -- same two-cycle shape as every other BRAM tap.
S_WORDRAM_W1: begin
state <= S_WORDRAM_W2;
end

S_WORDRAM_W2: begin
if (wordram_off[1])
fetch_byte <= wordram_off[0] ? wordram1_dout[15:8] : wordram1_dout[7:0];
else
fetch_byte <= wordram_off[0] ? wordram0_dout[15:8] : wordram0_dout[7:0];
state <= S_STORE_VAL;
end

S_SDRAM_REQ: begin
// Issue read request (rising edge of sdram_rd)
sdram_addr <= computed_sdram_addr;
sdram_rd   <= 1'b1;
state      <= S_SDRAM_WAIT;
end

S_SDRAM_WAIT: begin
// Keep sdram_rd asserted until SDRAM controller accepts (busy goes high)
sdram_rd <= 1'b1;
if (sdram_busy) begin
state    <= S_SDRAM_DONE;
end
end

S_SDRAM_DONE: begin
sdram_rd <= 1'b0;
// Wait for SDRAM access to complete (busy goes low)
if (!sdram_busy) begin
// Data now valid on sdram_dout
if (cur_addr[0])
fetch_byte <= sdram_dout[15:8];
else
fetch_byte <= sdram_dout[7:0];
state <= S_STORE_VAL;
if (!dbg_first_captured) begin
dbg_first_sdram <= sdram_dout;
dbg_first_captured <= 1'b1;
end
end
end

S_STORE_VAL: if (qry_mode) begin
// Realtime query: assemble little-endian value, advance to next byte.
case (qry_byte_idx[1:0])
2'd0: qry_value[ 7: 0] <= fetch_byte;
2'd1: qry_value[15: 8] <= fetch_byte;
2'd2: qry_value[23:16] <= fetch_byte;
2'd3: qry_value[31:24] <= fetch_byte;
endcase
qry_byte_idx <= qry_byte_idx + 3'd1;
if (qry_byte_idx + 3'd1 >= qry_num_bytes) begin
state <= S_QRY_WR_RESP;
end else begin
cur_addr <= cur_addr + 32'd1;  // computed_sdram_addr follows combinationally
state    <= S_DISPATCH;
end
end else begin
case (collect_cnt[2:0])
3'd0: collect_buf[ 7: 0] <= fetch_byte;
3'd1: collect_buf[15: 8] <= fetch_byte;
3'd2: collect_buf[23:16] <= fetch_byte;
3'd3: collect_buf[31:24] <= fetch_byte;
3'd4: collect_buf[39:32] <= fetch_byte;
3'd5: collect_buf[47:40] <= fetch_byte;
3'd6: collect_buf[55:48] <= fetch_byte;
3'd7: collect_buf[63:56] <= fetch_byte;
endcase
collect_cnt <= collect_cnt + 4'd1;
addr_idx    <= addr_idx + 13'd1;

if (collect_cnt == 4'd7 || (addr_idx + 13'd1 >= req_count[12:0])) begin
state <= S_FLUSH_BUF;
end else if (!addr_idx[0]) begin
state <= S_PARSE_ADDR;
end else begin
state <= S_READ_PAIR;
end
end

S_FLUSH_BUF: begin
ddram_wr_addr <= VALCACHE_BASE + 29'd1 + {16'd0, val_word_idx};
ddram_wr_din  <= collect_buf;
ddram_wr_be   <= (collect_cnt == 4'd8) ? 8'hFF
                  : ((8'd1 << collect_cnt[2:0]) - 8'd1);
ddram_wr_req  <= ~ddram_wr_req;
val_word_idx  <= val_word_idx + 13'd1;
collect_cnt   <= 4'd0;
collect_buf   <= 64'd0;

if (addr_idx >= req_count[12:0]) begin
return_state <= S_WRITE_RESP;
end else if (!addr_idx[0]) begin
return_state <= S_READ_PAIR;
end else begin
return_state <= S_PARSE_ADDR;
end
state <= S_DD_WR_WAIT;
end

S_WRITE_RESP: begin
ddram_wr_addr <= VALCACHE_BASE;
ddram_wr_din  <= {frame_counter + 32'd1, req_id};
ddram_wr_be   <= 8'hFF;
ddram_wr_req  <= ~ddram_wr_req;
return_state  <= S_WR_HDR0;
state         <= S_DD_WR_WAIT;
end

S_WR_HDR0: begin
ddram_wr_addr <= DDRAM_BASE;
ddram_wr_din  <= {CORE_VERSION, 8'h00, 8'd0, 32'h52414348};
ddram_wr_be   <= 8'hFF;
ddram_wr_req  <= ~ddram_wr_req;
return_state  <= S_WR_HDR1;
state         <= S_DD_WR_WAIT;
end

S_WR_HDR1: begin
ddram_wr_addr <= DDRAM_BASE + 29'd1;
ddram_wr_din  <= {32'd0, frame_counter + 32'd1};
ddram_wr_be   <= 8'hFF;
ddram_wr_req  <= ~ddram_wr_req;
frame_counter <= frame_counter + 32'd1;
return_state  <= S_WR_DBG;
state         <= S_DD_WR_WAIT;
end

S_WR_DBG: begin
// Debug info @ DDRAM_BASE+2 (offset 0x10):
// {version(8), dispatch_cnt(8), ok(16), oob(16), first_sdram(16)}
ddram_wr_addr <= DDRAM_BASE + 29'd2;
ddram_wr_din  <= {8'h02, dbg_dispatch_cnt, dbg_ok_cnt, dbg_oob_cnt, dbg_first_sdram};
ddram_wr_be   <= 8'hFF;
ddram_wr_req  <= ~ddram_wr_req;
return_state  <= S_RD_ARMCFG;
state         <= S_DD_WR_WAIT;
active        <= 1'b1;
end

// Read ARM config byte: bit 0 arms realtime-query mailbox polling.
S_RD_ARMCFG: begin
ddram_rd_addr <= ARM_CFG_ADDR;
ddram_rd_req  <= ~ddram_rd_req;
return_state  <= S_PARSE_ARMCFG;
state         <= S_DD_RD_WAIT;
end

S_PARSE_ARMCFG: begin
rtquery_armed <= rd_data[0];
state <= S_IDLE;
end

// Realtime query: reuse S_DISPATCH/SDRAM fetch (qry_mode reroutes S_STORE_VAL).
// computed_sdram_addr is combinational from cur_addr, so only cur_addr is set.
S_QRY_PARSE: begin
if (rd_data[7:0] != qry_last_seen_seq && rd_data[15:8] != 8'd0) begin
qry_request_seq <= rd_data[7:0];
qry_num         <= (rd_data[15:8] > 8'd16) ? 8'd16 : rd_data[15:8];
qry_idx         <= 4'd0;
state           <= S_QRY_RD_REQ;
end else begin
state <= S_IDLE;
end
end

S_QRY_RD_REQ: begin
ddram_rd_addr <= QUERY_REQ_BASE + {25'd0, qry_idx};
ddram_rd_req  <= ~ddram_rd_req;
return_state  <= S_QRY_SETUP;
state         <= S_DD_RD_WAIT;
end

S_QRY_SETUP: begin
cur_addr      <= rd_data[31:0];
qry_num_bytes <= (rd_data[34:32] == 3'd0 || rd_data[39:32] > 8'd4)
                 ? 3'd1 : rd_data[34:32];
qry_value     <= 32'd0;
qry_byte_idx  <= 3'd0;
qry_mode      <= 1'b1;
state         <= S_DISPATCH;
end

S_QRY_WR_RESP: begin
ddram_wr_addr <= QUERY_RESP_BASE + {25'd0, qry_idx};
ddram_wr_din  <= {32'd0, qry_value};
ddram_wr_be   <= 8'hFF;
ddram_wr_req  <= ~ddram_wr_req;
qry_idx       <= qry_idx + 4'd1;
if ({4'd0, qry_idx} + 8'd1 >= qry_num)
return_state <= S_QRY_WR_CTRL;
else
return_state <= S_QRY_RD_REQ;
state <= S_DD_WR_WAIT;
end

S_QRY_WR_CTRL: begin
qry_mode          <= 1'b0;
qry_last_seen_seq <= qry_request_seq;
ddram_wr_addr     <= QUERY_CTRL_ADDR;
ddram_wr_din      <= {24'd0, qry_request_seq, 16'd0, qry_num, qry_request_seq};
ddram_wr_be       <= 8'hFF;
ddram_wr_req      <= ~ddram_wr_req;
return_state      <= S_IDLE;
state             <= S_DD_WR_WAIT;
end

default: state <= S_IDLE;
endcase
end
end

endmodule
