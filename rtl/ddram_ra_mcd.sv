// Direct DDRAM bridge for MegaCD RetroAchievements
// No arbitration is needed since DDRAM is unused by this core.
// Translates toggle req/ack protocol to DDRAM Avalon bus.

module ddram_ra_mcd (
input         clk,

// Physical DDRAM interface
input         PHY_BUSY,
output  [7:0] PHY_BURSTCNT,
output [28:0] PHY_ADDR,
input  [63:0] PHY_DOUT,
input         PHY_DOUT_READY,
output        PHY_RD,
output [63:0] PHY_DIN,
output  [7:0] PHY_BE,
output        PHY_WE,

// RA write channel (toggle req/ack)
input  [28:0] ra_wr_addr,
input  [63:0] ra_wr_din,
input   [7:0] ra_wr_be,
input         ra_wr_req,
output reg    ra_wr_ack,

// RA read channel (toggle req/ack)
input  [28:0] ra_rd_addr,
input         ra_rd_req,
output reg    ra_rd_ack,
output reg [63:0] ra_rd_dout
);

// Synchronize toggle signals (defensive even if same clock domain)
reg ra_wr_req_s1, ra_wr_req_s2;
reg ra_rd_req_s1, ra_rd_req_s2;
always @(posedge clk) begin
ra_wr_req_s1 <= ra_wr_req;
ra_wr_req_s2 <= ra_wr_req_s1;
ra_rd_req_s1 <= ra_rd_req;
ra_rd_req_s2 <= ra_rd_req_s1;
end

localparam S_IDLE    = 2'd0;
localparam S_RA_WR   = 2'd1;
localparam S_RA_RD   = 2'd2;
localparam S_RA_WAIT = 2'd3;

reg [1:0] state = S_IDLE;

// Latch request parameters when detected
reg [28:0] wr_addr_r;
reg [63:0] wr_din_r;
reg  [7:0] wr_be_r;
reg [28:0] rd_addr_r;

// Combinational outputs, keep RD/WE asserted during full state
assign PHY_WE       = (state == S_RA_WR);
assign PHY_RD       = (state == S_RA_RD);
assign PHY_BURSTCNT = 8'd1;
assign PHY_ADDR     = (state == S_RA_WR) ? wr_addr_r : rd_addr_r;
assign PHY_DIN      = wr_din_r;
assign PHY_BE       = (state == S_RA_WR) ? wr_be_r : 8'hFF;

always @(posedge clk) begin
case (state)
S_IDLE: begin
if (!PHY_BUSY) begin
if (ra_wr_req_s2 != ra_wr_ack) begin
wr_addr_r <= ra_wr_addr;
wr_din_r  <= ra_wr_din;
wr_be_r   <= ra_wr_be;
state     <= S_RA_WR;
end else if (ra_rd_req_s2 != ra_rd_ack) begin
rd_addr_r <= ra_rd_addr;
state     <= S_RA_RD;
end
end
end

S_RA_WR: begin
// Write is presented while state is S_RA_WR
if (!PHY_BUSY) begin
ra_wr_ack <= ra_wr_req_s2;
state     <= S_IDLE;
end
end

S_RA_RD: begin
// Read is presented while state is S_RA_RD
if (!PHY_BUSY)
state <= S_RA_WAIT;
end

S_RA_WAIT: begin
if (PHY_DOUT_READY) begin
ra_rd_dout <= PHY_DOUT;
ra_rd_ack  <= ra_rd_req_s2;
state      <= S_IDLE;
end
end
endcase
end

endmodule
