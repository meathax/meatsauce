//============================================================================
// boomrang video (MAME liberate_v.cpp screen_update_boomrang)
//
// Layer order: BG LAYER1 -> sprites pri8 -> BG LAYER0 -> sprites pri0 -> FG
//
// This is a hardware pipeline, not a per-pixel software renderer. Every memory
// is a synchronous-read BRAM and each pixel gets an 8-clock fetch window (48 MHz
// / 6 MHz dot clock), sequenced by hvgen's `dot` phase.
//
// GFX ROMs are split so that one pixel never needs more than one read from any
// single block:
//   gfx1 -> 3 x 24K plane BRAMs (normalized RGN_FRAC(1,3) slots at
//           0/0x6000/0xC000). Yellow Cab and Boomer Rang'r pad each 16K plane.
//           Port A serves the FG, port B the sprite engine.
//   gfx2 -> 3 x 8K bank BRAMs, which is exactly how MAME's tiles1/tiles2
//           layouts carve the region up:
//             bank A 0x0000 : tiles1 plane2 (bits 3:0) + plane1 (bits 7:4)
//             bank B 0x2000 : tiles2 plane2 (bits 3:0) + plane1 (bits 7:4)
//             bank C 0x4000 : plane0, tiles1 in bits 3:0, tiles2 in bits 7:4
//           so a BG pixel costs 2 useful reads, and one byte covers 4 pixels.
//
// Sprites are evaluated and drawn into a ping-pong line buffer across the whole
// preceding scanline (384 dots x 8 = 3072 clocks), one pixel per clock.
//============================================================================

import yellowcab_rom_map::*;

module video (
  input             clk_sys,
  input             reset,
  input       [7:0] game_variant,

  input      [15:0] cpu_ab,
  input       [7:0] cpu_dout,
  input             rw,
  input             color_cs,
  input             video_cs,
  input             sprite_cs,
  input             pro_palette_cs,
  input             pro_bg_cs,
  input             pro_char_cs,

  input       [7:0] io_ram0,
  input       [7:0] io_ram1,
  input       [7:0] io_ram2,
  input       [7:0] io_ram3,
  input       [7:0] io_ram4,
  input       [7:0] io_ram5,
  input       [7:0] io_ram6,

  input             ioctl_download,
  input      [26:0] ioctl_addr,
  input       [7:0] ioctl_dout,
  input             ioctl_wr,

  // user1 (BG tilemap ROM) is shared with the main CPU's bank view
  input      [13:0] user1_cpu_addr,
  output      [7:0] user1_cpu_q,

  output            hb,
  output            vb,
  output            hs,
  output            vs,
  output            ce_pix,
  output      [3:0] red,
  output      [3:0] green,
  output      [3:0] blue,

  input             prom_wr,
  input       [4:0] prom_addr,
  input       [7:0] prom_data,

  output      [7:0] color_dout,
  output      [7:0] video_dout,
  output      [7:0] sprite_dout,
  output      [7:0] pro_palette_dout,
  output      [7:0] pro_bg_dout,
  output      [7:0] pro_char_dout
);

wire [8:0] h, v;
wire [2:0] dot;
wire is_liberate = (game_variant == 8'h01);
wire is_prosport = (game_variant == 8'h03);

hvgen u_hv(
  .clk_sys ( clk_sys ),
  .reset   ( reset   ),
  .hb      ( hb      ),
  .vb      ( vb      ),
  .hs      ( hs      ),
  .vs      ( vs      ),
  .hcount  ( h       ),
  .vcount  ( v       ),
  .dot     ( dot     ),
  .ce_pix  ( ce_pix  )
);

//--------------------------------------------------------------------------
// ioctl decode
//--------------------------------------------------------------------------
wire ioctl_stb = ioctl_download && ioctl_wr;

wire in_gfx1  = (ioctl_addr >= GFX1_BASE)  && (ioctl_addr < GFX1_BASE  + GFX1_SIZE);
wire in_gfx2  = (ioctl_addr >= GFX2_BASE)  && (ioctl_addr < GFX2_BASE  + GFX2_SIZE);
wire in_user1 = (ioctl_addr >= USER1_BASE) && (ioctl_addr < USER1_BASE + USER1_SIZE);

wire [26:0] gfx1_off = ioctl_addr - GFX1_BASE[26:0];   // 0..0xBFFF
wire [26:0] gfx2_off = ioctl_addr - GFX2_BASE[26:0];   // 0..0x7FFF (0x6000 used)
wire [26:0] usr1_off = ioctl_addr - USER1_BASE[26:0];  // 0..0x3FFF

wire [1:0]  gfx1_plane = (gfx1_off < 27'h06000) ? 2'd0 :
                         (gfx1_off < 27'h0C000) ? 2'd1 : 2'd2;
wire [26:0] gfx1_plane_off = (gfx1_plane == 2'd0) ? gfx1_off :
                              (gfx1_plane == 2'd1) ? (gfx1_off - 27'h06000) :
                                                    (gfx1_off - 27'h0C000);
wire [14:0] gfx1_a = gfx1_plane_off[14:0];
wire [1:0]  gfx2_bank  = gfx2_off[14:13];   // 3 x 8K
wire [12:0] gfx2_a     = gfx2_off[12:0];

//--------------------------------------------------------------------------
// Scroll / control
//--------------------------------------------------------------------------
// Liberation clears and rebuilds foreground borders during active scanout.
// Capture its display state at VBLANK so one output frame cannot mix the
// cleared map, restored borders and background-enable bit from different times.
reg [7:0] frame_io [0:6];
reg [9:0] frame_copy_addr, frame_copy_addr_d;
reg frame_copy_busy, frame_copy_we, frame_valid;
wire frame_start = is_liberate && h == 9'd0 && v == 9'd248 && dot == 3'd0;
wire [7:0] io_ram0_render = is_liberate ? frame_io[0] : io_ram0;
wire [7:0] io_ram1_render = is_liberate ? frame_io[1] : io_ram1;
wire [7:0] io_ram2_render = is_liberate ? frame_io[2] : io_ram2;
wire [7:0] io_ram3_render = is_liberate ? frame_io[3] : io_ram3;
wire [7:0] io_ram4_render = is_liberate ? frame_io[4] : io_ram4;
wire [7:0] io_ram5_render = is_liberate ? frame_io[5] : io_ram5;
wire [7:0] io_ram6_render = is_liberate ? frame_io[6] : io_ram6;
always @(posedge clk_sys) begin
  if (reset) begin
    frame_copy_addr <= 10'd0;
    frame_copy_addr_d <= 10'd0;
    frame_copy_busy <= 1'b0;
    frame_copy_we <= 1'b0;
    frame_valid <= 1'b0;
    for (int i = 0; i < 7; i++) frame_io[i] <= 8'd0;
  end else begin
    frame_copy_we <= frame_copy_busy;
    if (frame_copy_busy) begin
      frame_copy_addr_d <= frame_copy_addr;
      if (frame_copy_addr == 10'd1023) frame_copy_busy <= 1'b0;
      else frame_copy_addr <= frame_copy_addr + 10'd1;
    end
    if (frame_start) begin
      frame_copy_busy <= 1'b1;
      frame_copy_addr <= 10'd0;
      frame_io[0] <= io_ram0;
      frame_io[1] <= io_ram1;
      frame_io[2] <= io_ram2;
      frame_io[3] <= io_ram3;
      frame_io[4] <= io_ram4;
      frame_io[5] <= io_ram5;
      frame_io[6] <= io_ram6;
    end
    if (frame_copy_we && frame_copy_addr_d == 10'd1023) frame_valid <= 1'b1;
  end
end

wire [8:0] scrollx    = is_prosport ? {io_ram0_render[1], io_ram1_render} : {1'b0, io_ram0_render};
wire [8:0] scrolly    = is_prosport ? {io_ram0_render[3], 8'h00}   : {1'b0, io_ram1_render};
wire       bg_disable = io_ram6_render[2];
wire [1:0] bg_color   = io_ram6_render[5:4];
wire       flip       = is_prosport ? io_ram0_render[7] : io_ram6_render[0];

// Screen flip is modelled the way MAME's flip_screen_set does for tilemaps:
// mirror the scan coordinate. Sprites are NOT flipped here -- MAME's
// boomrang_draw_sprites applies flip to sx/sy itself.
wire [7:0] fx = flip ? (8'd255 - h[7:0]) : h[7:0];
wire [7:0] fy = flip ? (8'd255 - v[7:0]) : v[7:0];

//--------------------------------------------------------------------------
// FG: 8x8x3 planar, fix_scan = (row & 0x1f) + ((31 - (col & 0x1f)) << 5)
//--------------------------------------------------------------------------
wire [4:0] fg_col = fx[7:3];
wire [4:0] fg_row = fy[7:3];
wire [9:0] fg_idx = { (5'd31 - fg_col), fg_row };

wire [7:0] fg_live_lo, fg_live_hi, fg_frame_lo, fg_frame_hi;
wire [7:0] fg_lo = is_liberate ? fg_frame_lo : fg_live_lo;
wire [7:0] fg_hi = is_liberate ? fg_frame_hi : fg_live_hi;
// Foreground map data is valid from dot 1.
reg  [7:0] fg_p0, fg_p1, fg_p2;

// MAME get_fix_tile_info: tile = videoram + (colorram << 8), gfx(0) has 2048
// elements so only colorram[2:0] survives; color = (colorram & 0x70) >> 4, but
// the 32-byte PROM is 4 banks of 8 pens, so only 2 bits can address anything.
wire [10:0] fg_code = is_prosport ? {1'b0, fg_hi[1:0], fg_lo}
                                  : {fg_hi[2:0], fg_lo};
wire  [1:0] fg_pal  = fg_hi[5:4];
// fx/fy are already the flipped scan coordinates, so they select the flipped
// pixel inside the tile too. Flipping fg_px/fg_py a second time left the FG
// glyphs unmirrored when flip was set.
wire  [2:0] fg_py   = fy[2:0];
wire  [2:0] fg_px   = fx[2:0];
wire [14:0] pro_gfx_base = (io_ram0_render[5:4] == 2'd1) ? 15'h2000 :
                            (io_ram0_render[5:4] == 2'd2) ? 15'h0000 : 15'h4000;
wire [14:0] fg_local_addr = {1'b0, fg_code, fg_py}; // code*8 + py
wire [14:0] fg_gaddr = is_prosport ? (pro_gfx_base + fg_local_addr)
                                   : fg_local_addr;

// MAME drawgfx: bit = 0x80 >> (bitnum & 7), i.e. MSB first
wire [2:0] fg_bit = 3'd7 - fg_px;
wire [2:0] fg_pix = { fg_p2[fg_bit], fg_p1[fg_bit], fg_p0[fg_bit] };
wire [5:0] fg_pen = (fg_pix == 3'd0) ? 6'd32 :
                    is_prosport ? {3'b001, fg_pix} : {1'b0, fg_pal, fg_pix};

//--------------------------------------------------------------------------
// BG: 16x16 from gfx2 via the user1 page table
//--------------------------------------------------------------------------
// MAME boomrang: set_scrollx(0, -io_ram[0]), set_scrolly(0, io_ram[1]).
//
// Sign derivation from tilemap.cpp, because getting this backwards makes the
// background scroll against the sprites:
//   draw_instance(..., xpos, ypos) writes the tilemap origin at
//     dest.pix(y1, xpos)                       => screen = map + xpos
//   xpos comes from effective_rowscroll(), which returns
//     m_dx - m_rowscroll[i]  (m_dx = 0)        => xpos = -scroll_value
//   therefore                                     map = screen + scroll_value
// Substituting the two calls above:
//   map_x = screen_x + (-io_ram[0]) = screen_x - io_ram[0]
//   map_y = screen_y + ( io_ram[1]) = screen_y + io_ram[1]
wire [8:0] bmap_x = {1'b0, fx} - scrollx;
wire [8:0] bmap_y = {1'b0, fy} + scrolly;
wire [4:0] bg_col = bmap_x[8:4];
wire [4:0] bg_row = bmap_y[8:4];
wire [3:0] bg_lx  = bmap_x[3:0];
wire [3:0] bg_ly  = bmap_y[3:0];

// back_scan: (row & 0xf) + ((15 - (col & 0xf)) << 4) + ((row & 0x10) << 5)
//                                                    + ((col & 0x10) << 4)
wire [9:0] bg_tidx = {6'd0, bg_row[3:0]}
                   + {2'd0, (4'd15 - bg_col[3:0]), 4'd0}
                   + {bg_row[4], 9'd0}
                   + {1'b0, bg_col[4], 8'd0};

// get_back_tile_info page select from io_ram[2..5]
wire [7:0] bg_page = bg_tidx[8] ? (bg_tidx[9] ? io_ram5_render : io_ram4_render)
                                : (bg_tidx[9] ? io_ram3_render : io_ram2_render);
wire [13:0] u1_addr = { bg_page[5:0], bg_tidx[7:0] };  // user1 is 16K

wire [7:0] bg_tile;          // valid from dot 1
wire       bg_bank3 = bg_tile[7];
wire [6:0] bg_code  = bg_tile[6:0];

// byte = code*64 + ly*4 + (3 - lx[3:2])   (xoffset 24..27,16..19,8..11,0..3)
wire [12:0] bg_gaddr = { bg_code, bg_ly, (2'd3 - bg_lx[3:2]) };

reg [7:0] bg_a, bg_b, bg_c;
wire [7:0] bg_hi_byte = bg_bank3 ? bg_b : bg_a;
// "bit offset 4" lands in verilog bits 3:0, "bit offset 0" in bits 7:4
wire [2:0] bg_bit_h = 3'd3 - {1'b0, bg_lx[1:0]};
wire [2:0] bg_bit_l = 3'd7 - {1'b0, bg_lx[1:0]};
wire [2:0] bg_pix = { bg_hi_byte[bg_bit_h],
                      bg_hi_byte[bg_bit_l],
                      bg_bank3 ? bg_c[bg_bit_l] : bg_c[bg_bit_h] };

wire [5:0] bg_pen_val = {1'b0, bg_color, bg_pix};
wire [7:0] gfx2_q [0:2];

// Pro Sports owns its 32x32 background map in RAM. Each byte's high nibble is
// a tile number; back_scan bit 3 supplies the position-dependent +$10 bank and
// IO[0].5 supplies the Pro Bowling +$20 bank.
wire [7:0] pro_bg_tile;
wire [5:0] pro_bg_code = {io_ram0_render[5], bg_tidx[3], pro_bg_tile[7:4]};
wire [12:0] pro_bg_addr0 = {pro_bg_code, 6'd0}
                              + {7'd0, (2'd3 - bg_lx[3:2]), 4'd0}
                              + {9'd0, bg_ly};
wire [12:0] pro_bg_addr1 = 13'h1000 + pro_bg_addr0;
// MAME pro_tiles planes, MSB first: { 4, 0, RGN_FRAC(1,2)+4 }. The first-half
// "+4" plane is pen bit 2 and the second-half plane is pen bit 0. Swapping
// them leaves the symmetric pens 0/2/5/7 intact (the bowling lane stripes) but
// turns pen 4/6 into 1/3, which blacked out the orange lane floor.
wire [2:0] pro_bg_bit = 3'd3 - {1'b0, bg_lx[1:0]};
wire [2:0] pro_bg_pix = {gfx2_q[0][pro_bg_bit],
                         gfx2_q[0][pro_bg_bit + 3'd4],
                         gfx2_q[1][pro_bg_bit]};
wire [5:0] pro_bg_pen = {3'b000, pro_bg_pix};

// MAME set_transmask(0, fgmask=0x0001, bgmask=0x007e); tilemap.cpp:574-583 --
// a SET mask bit marks the pen TRANSPARENT for that layer. So LAYER1 (the
// bottom pass) is opaque on pens 0 and 7, LAYER0 (the top pass) on pens 1..7.
// Pen 7 is drawn by both, which is what puts it above the pri-8 sprites.
wire bg_l1_hit = !bg_disable && ((bg_pix == 3'd0) || (bg_pix == 3'd7));
wire bg_l0_hit = !bg_disable && (bg_pix != 3'd0);

//--------------------------------------------------------------------------
// CPU-visible VRAM (port A = CPU, port B = video)
//--------------------------------------------------------------------------
bram_tdp #(.DW(8), .AW(10)) u_colorram (
  .clk(clk_sys),
  .a_addr(cpu_ab[9:0]), .a_din(cpu_dout), .a_we(color_cs && !rw), .a_dout(color_dout),
  .b_addr(frame_copy_busy ? frame_copy_addr : fg_idx),
  .b_din(8'd0), .b_we(1'b0), .b_dout(fg_live_hi)
);

bram_tdp #(.DW(8), .AW(10)) u_videoram (
  .clk(clk_sys),
  .a_addr(cpu_ab[9:0]), .a_din(cpu_dout), .a_we(video_cs && !rw), .a_dout(video_dout),
  .b_addr(frame_copy_busy ? frame_copy_addr : fg_idx),
  .b_din(8'd0), .b_we(1'b0), .b_dout(fg_live_lo)
);

bram_sdp #(.DW(8), .AW(10)) u_frame_colorram (
  .clk(clk_sys), .wr_addr(frame_copy_addr_d), .wr_din(fg_live_hi),
  .wr_en(frame_copy_we), .rd_addr(fg_idx), .rd_dout(fg_frame_hi)
);
bram_sdp #(.DW(8), .AW(10)) u_frame_videoram (
  .clk(clk_sys), .wr_addr(frame_copy_addr_d), .wr_din(fg_live_lo),
  .wr_en(frame_copy_we), .rd_addr(fg_idx), .rd_dout(fg_frame_lo)
);

bram_tdp #(.DW(8), .AW(10)) u_pro_bg_vram (
  .clk(clk_sys),
  .a_addr(cpu_ab[9:0]), .a_din(cpu_dout),
  .a_we(pro_bg_cs && !rw), .a_dout(pro_bg_dout),
  .b_addr(bg_tidx), .b_din(8'd0), .b_we(1'b0), .b_dout(pro_bg_tile)
);

// The programmable BGR233 palette is mirrored at $0200/$2200. Only the first
// 32 entries are addressable and the renderer uses pens 0-15.
reg [7:0] pro_palette [0:31];
always @(posedge clk_sys)
  if (pro_palette_cs && !rw) pro_palette[cpu_ab[4:0]] <= cpu_dout;
assign pro_palette_dout = pro_palette[cpu_ab[4:0]];

//--------------------------------------------------------------------------
// Sprite RAM: 512 entries x 4 bytes, held as 4 byte-lanes so the sprite engine
// can read a whole entry in one clock while the CPU still writes single bytes.
//--------------------------------------------------------------------------
wire [8:0] sp_slot_rd;
wire [7:0] spr_q [0:3];
wire [7:0] spr_live_q [0:3];
wire [31:0] spr_frame_q;
bram_sdp #(.DW(32), .AW(9)) u_frame_sprites (
  .clk(clk_sys), .wr_addr(frame_copy_addr_d[8:0]),
  .wr_din({spr_live_q[3], spr_live_q[2], spr_live_q[1], spr_live_q[0]}),
  .wr_en(frame_copy_we && !frame_copy_addr_d[9]),
  .rd_addr(sp_slot_rd), .rd_dout(spr_frame_q)
);
wire [7:0] spr_cpu_q [0:3];

genvar gi;
generate
  for (gi = 0; gi < 4; gi = gi + 1) begin : g_spr
    assign spr_q[gi] = is_liberate ? spr_frame_q[gi*8 +: 8] : spr_live_q[gi];
    bram_tdp #(.DW(8), .AW(9)) u_spr (
      .clk(clk_sys),
      .a_addr(cpu_ab[10:2]), .a_din(cpu_dout),
      .a_we(sprite_cs && !rw && (cpu_ab[1:0] == gi[1:0])), .a_dout(spr_cpu_q[gi]),
      .b_addr(frame_copy_busy ? frame_copy_addr[8:0] : sp_slot_rd),
      .b_din(8'd0), .b_we(1'b0), .b_dout(spr_live_q[gi])
    );
  end
endgenerate

assign sprite_dout = spr_cpu_q[cpu_ab[1:0]];

//--------------------------------------------------------------------------
// GFX ROMs
//--------------------------------------------------------------------------
wire [14:0] sp_gaddr;
wire [12:0] pro_sp_gaddr;
wire [7:0]  fg_pq [0:2];
wire [7:0]  sp_pq [0:2];
wire [7:0]  dyn_fg_q [0:2];
wire [7:0]  dyn_sp_q [0:2];

wire [1:0] pro_char_plane = (cpu_ab < 16'h1000) ? 2'd0 :
                            (cpu_ab < 16'h1800) ? 2'd1 : 2'd2;
wire [12:0] pro_char_addr = 13'h0800 + {2'b00, cpu_ab[10:0]};
wire [12:0] dyn_a_addr = ioctl_download ? gfx1_plane_off[12:0] :
                         pro_char_cs ? pro_char_addr : fg_local_addr[12:0];

generate
  for (gi = 0; gi < 3; gi = gi + 1) begin : g_gfx1
    bram_tdp #(.DW(8), .AW(15), .DEPTH(24576)) u_g1 (
      .clk(clk_sys),
      // Port A: FG fetch, plus the ioctl download (CPUs are held during load)
      .a_addr(ioctl_download ? gfx1_a : fg_gaddr),
      .a_din(ioctl_dout),
      .a_we(ioctl_stb && in_gfx1 && (gfx1_plane == gi[1:0])),
      .a_dout(fg_pq[gi]),
      // Port B: sprite engine
      .b_addr(sp_gaddr), .b_din(8'd0), .b_we(1'b0), .b_dout(sp_pq[gi])
    );
  end
endgenerate

// Pro Golf can rewrite the middle 2K of each selected graphics plane through
// $0800-$1fff. Keep a dedicated dual-port copy of the golf bank so foreground
// and sprite reads remain concurrent.
generate
  for (gi = 0; gi < 3; gi = gi + 1) begin : g_dyn_gfx
    bram_tdp #(.DW(8), .AW(13)) u_dyn (
      .clk(clk_sys),
      .a_addr(dyn_a_addr), .a_din(ioctl_download ? ioctl_dout : cpu_dout),
      .a_we((ioctl_stb && in_gfx1 && (gfx1_plane == gi[1:0]) &&
             (gfx1_plane_off >= 27'h04000)) ||
            (pro_char_cs && !rw && (pro_char_plane == gi[1:0]))),
      .a_dout(dyn_fg_q[gi]),
      .b_addr(pro_sp_gaddr), .b_din(8'd0), .b_we(1'b0), .b_dout(dyn_sp_q[gi])
    );
  end
endgenerate

assign pro_char_dout = dyn_fg_q[pro_char_plane];

generate
  for (gi = 0; gi < 3; gi = gi + 1) begin : g_gfx2
    wire [12:0] rd_addr = is_prosport ? ((gi == 1) ? pro_bg_addr1 : pro_bg_addr0)
                                        : bg_gaddr;
    bram_sdp #(.DW(8), .AW(13)) u_g2 (
      .clk(clk_sys),
      .wr_addr(gfx2_a), .wr_din(ioctl_dout),
      .wr_en(ioctl_stb && in_gfx2 &&
             (is_prosport ? ((gfx2_off < 27'h02000) && (gi < 2)) :
                            (gfx2_bank == gi[1:0]))),
      .rd_addr(rd_addr), .rd_dout(gfx2_q[gi])
    );
  end
endgenerate

// user1: main CPU bank view on port A, BG tile lookup on port B
bram_tdp #(.DW(8), .AW(14)) u_user1 (
  .clk(clk_sys),
  .a_addr(ioctl_download ? usr1_off[13:0] : user1_cpu_addr),
  .a_din(ioctl_dout), .a_we(ioctl_stb && in_user1), .a_dout(user1_cpu_q),
  .b_addr(u1_addr),   .b_din(8'd0), .b_we(1'b0),    .b_dout(bg_tile)
);

//--------------------------------------------------------------------------
// Per-pixel fetch pipeline
//   dot 0 : addresses presented (fg_idx, u1_addr) -- combinational
//   dot 1 : fg_lo/fg_hi/bg_tile valid -> gfx addresses presented
//   dot 2 : (address settle)
//   dot 3 : plane bytes valid -> latch
//   dot 6 : composite latched, ce_pix asserted for dot 7
//--------------------------------------------------------------------------
always @(posedge clk_sys) begin
  if (dot == 3'd3) begin
    fg_p0 <= (is_prosport && io_ram0_render[6]) ? dyn_fg_q[0] : fg_pq[0];
    fg_p1 <= (is_prosport && io_ram0_render[6]) ? dyn_fg_q[1] : fg_pq[1];
    fg_p2 <= (is_prosport && io_ram0_render[6]) ? dyn_fg_q[2] : fg_pq[2];
    bg_a  <= gfx2_q[0];
    bg_b  <= gfx2_q[1];
    bg_c  <= gfx2_q[2];
  end
end

//--------------------------------------------------------------------------
// Sprite engine
//--------------------------------------------------------------------------
localparam [2:0] SP_CLEAR = 3'd0,
                 SP_SCAN0 = 3'd1,
                 SP_SCAN1 = 3'd2,
                 SP_FETCH = 3'd3,
                 SP_DRAW  = 3'd4,
                 SP_DONE  = 3'd5;

reg [2:0] sp_st;
reg [9:0] sp_slot;
reg [8:0] sp_clr;
reg [4:0] sp_px;
reg [2:0] sp_fetch_cnt;
reg       sp_second;      // drawing the second tile of a 16x32 sprite
reg       wr_bank;
reg [7:0] render_y;

reg [8:0] sp_code0, sp_code1;
reg [8:0] sp_code_cur;
reg [7:0] sp_sx;
reg [7:0] sp_sy0, sp_sy1;
reg [3:0] sp_ly;
reg       sp_fx, sp_fy, sp_multi, sp_pri, sp_color;

reg [7:0] sp_left [0:2];
reg [7:0] sp_right[0:2];

// line buffers: {bank, x}
reg [8:0] lb_waddr;
reg [5:0] lb_wdata;
reg       lb_we_hi, lb_we_lo;

wire [5:0] sp_hi_pen, sp_lo_pen;

// Read the bank that was just filled -- it is written only during the previous
// line, so during this line's active display it is stable. Indexed by raw h:
// MAME's sprite code already produced screen coordinates.
bram_tdp #(.DW(6), .AW(9)) u_lb_hi (
  .clk(clk_sys),
  .a_addr(lb_waddr), .a_din(lb_wdata), .a_we(lb_we_hi), .a_dout(),
  .b_addr({wr_bank, h[7:0]}), .b_din(6'd0), .b_we(1'b0), .b_dout(sp_hi_pen)
);

bram_tdp #(.DW(6), .AW(9)) u_lb_lo (
  .clk(clk_sys),
  .a_addr(lb_waddr), .a_din(lb_wdata), .a_we(lb_we_lo), .a_dout(),
  .b_addr({wr_bank, h[7:0]}), .b_din(6'd0), .b_we(1'b0), .b_dout(sp_lo_pen)
);

// Sprite entry currently under evaluation
wire [7:0] s0 = spr_q[0];
wire [7:0] s1 = spr_q[1];
wire [7:0] s2 = spr_q[2];
wire [7:0] s3 = spr_q[3];

assign sp_slot_rd = sp_slot[8:0];
assign pro_sp_gaddr = {sp_code_cur[7:0], 5'd0}
                    + {8'd0, (sp_fetch_cnt == 3'd0) ? 5'd16 : 5'd0}
                    + {9'd0, sp_ly};
assign sp_gaddr   = is_prosport ? (pro_gfx_base + {2'b00, pro_sp_gaddr}) :
                    ({1'b0, sp_code_cur, 5'd0}
                    + {10'd0, (sp_fetch_cnt == 3'd0) ? 5'd16 : 5'd0}
                    + {11'd0, sp_ly});

// MAME liberate_draw_sprites / boomrang_draw_sprites, selected per variant.
wire       e_active = is_liberate ? 1'b1 : (s0[0] == 1'b1);
wire       e_multi  = is_prosport ? 1'b0 : s0[4];
// Pro Sports' driver/hardware sequence samples bit 4 for the +16 Y-origin
// adjustment and only then disables the second 16x16 half.  It therefore
// remains a single-height sprite, but bit 4 still changes its position.
wire       e_multi_y = is_prosport ? s0[4] : e_multi;
wire       e_fy     = s0[1];
wire       e_fx     = (is_liberate || is_prosport) ? s0[2] : 1'b0;
wire [8:0] e_code   = is_prosport ? {1'b0, s1} :
                      is_liberate ? {s0[5], s1} : {s0[7:5], s1};
wire [7:0] e_sy_boom = 8'd240 - (e_multi_y ? (s2 + 8'd16) : s2);
wire [7:0] e_sy_lib  = (8'd240 - s2) - ((e_multi && !e_fy) ? 8'd16 : 8'd0);
wire [7:0] e_sy_n   = is_liberate ? e_sy_lib : e_sy_boom;
wire [7:0] e_sx_n   = 8'd240 - s3;
// Boomer Rang'r swaps the two codes for a flipped double-height sprite;
// Liberation always draws code then code+1 and changes their Y placement.
wire [8:0] e_code_a = (!is_liberate && e_fy && e_multi) ? (e_code + 9'd1) : e_code;
wire [8:0] e_code_b = (!is_liberate && e_fy && e_multi) ? e_code : (e_code + 9'd1);
wire [7:0] e_sy     = flip ? (8'd240 - e_sy_n) : e_sy_n;
wire [7:0] e_sx     = flip ? (8'd240 - e_sx_n) : e_sx_n;
wire [7:0] e_sy2_lib = flip ? (e_fy ? (e_sy + 8'd16) : (e_sy - 8'd16))
                             : (e_fy ? (e_sy - 8'd16) : (e_sy + 8'd16));
wire [7:0] e_sy2    = is_liberate ? e_sy2_lib
                                  : (flip ? (e_sy - 8'd16) : (e_sy + 8'd16));
wire       e_fx_f   = flip ? ~e_fx : e_fx;
wire       e_fy_f   = flip ? ~e_fy : e_fy;

// 9-bit so a sprite near the bottom is clipped, not wrapped (MAME clips)
wire [8:0] dy0 = {1'b0, render_y} - {1'b0, e_sy};
wire [8:0] dy1 = {1'b0, render_y} - {1'b0, e_sy2};
wire       hit0 = (dy0 < 9'd16);
wire       hit1 = e_multi && (dy1 < 9'd16);

wire [8:0] draw_x = {1'b0, sp_sx} + {5'd0, sp_px[3:0]};
wire [3:0] sp_src_x = sp_fx ? (4'd15 - sp_px[3:0]) : sp_px[3:0];
wire [2:0] sp_bit = 3'd7 - sp_src_x[2:0];
wire [2:0] sp_pix = sp_src_x[3]
   ? { sp_right[2][sp_bit], sp_right[1][sp_bit], sp_right[0][sp_bit] }
   : { sp_left [2][sp_bit], sp_left [1][sp_bit], sp_left [0][sp_bit] };

always @(posedge clk_sys) begin
  lb_we_hi <= 1'b0;
  lb_we_lo <= 1'b0;

  if (reset) begin
    sp_st    <= SP_DONE;
    wr_bank  <= 1'b0;
    sp_slot  <= 10'd0;
    sp_clr   <= 9'd0;
  end else if (h == 9'd0 && dot == 3'd0) begin
    // Start of a line: flip banks and build the buffer for the NEXT line.
    wr_bank   <= ~wr_bank;
    render_y  <= v[7:0] + 8'd1;
    sp_st     <= SP_CLEAR;
    sp_clr    <= 9'd0;
    sp_slot   <= 10'd0;
    sp_second <= 1'b0;
  end else begin
    case (sp_st)
      SP_CLEAR: begin
        lb_waddr <= { ~wr_bank, sp_clr[7:0] };
        lb_wdata <= 6'd32;
        lb_we_hi <= 1'b1;
        lb_we_lo <= 1'b1;
        if (sp_clr == 9'd255) sp_st <= SP_SCAN0;
        sp_clr <= sp_clr + 9'd1;
      end

      // Address presented in SCAN0, entry valid in SCAN1 (BRAM latency 1)
      SP_SCAN0: sp_st <= SP_SCAN1;

      SP_SCAN1: begin
        if (e_active && (hit0 || hit1)) begin
          sp_multi <= e_multi;
          sp_pri   <= (is_liberate || is_prosport) ? 1'b0 : s0[3];
          sp_color <= is_prosport ? 1'b1 :
                      is_liberate ? s1[3] : s0[2];
          sp_fx    <= e_fx_f;
          sp_fy    <= e_fy_f;
          sp_sx    <= e_sx;
          sp_sy0   <= e_sy;
          sp_sy1   <= e_sy2;
          sp_code0 <= e_code_a;
          sp_code1 <= e_code_b;
          if (hit0) begin
            sp_code_cur <= e_code_a;
            sp_ly       <= e_fy_f ? (4'd15 - dy0[3:0]) : dy0[3:0];
            sp_second   <= 1'b0;
          end else begin
            sp_code_cur <= e_code_b;
            sp_ly       <= e_fy_f ? (4'd15 - dy1[3:0]) : dy1[3:0];
            sp_second   <= 1'b1;
          end
          sp_fetch_cnt <= 3'd0;
          sp_st        <= SP_FETCH;
        end else begin
          if (sp_slot == 10'd511) sp_st <= SP_DONE;
          else begin
            sp_slot <= sp_slot + 10'd1;
            sp_st   <= SP_SCAN0;
          end
        end
      end

      // 0: left-half address out. 1: right-half address out, left data in.
      // 2: right data in.
      SP_FETCH: begin
        if (sp_fetch_cnt == 3'd1) begin
          sp_left[0] <= (is_prosport && io_ram0_render[6]) ? dyn_sp_q[0] : sp_pq[0];
          sp_left[1] <= (is_prosport && io_ram0_render[6]) ? dyn_sp_q[1] : sp_pq[1];
          sp_left[2] <= (is_prosport && io_ram0_render[6]) ? dyn_sp_q[2] : sp_pq[2];
        end
        if (sp_fetch_cnt == 3'd2) begin
          sp_right[0] <= (is_prosport && io_ram0_render[6]) ? dyn_sp_q[0] : sp_pq[0];
          sp_right[1] <= (is_prosport && io_ram0_render[6]) ? dyn_sp_q[1] : sp_pq[1];
          sp_right[2] <= (is_prosport && io_ram0_render[6]) ? dyn_sp_q[2] : sp_pq[2];
          sp_px       <= 5'd0;
          sp_st       <= SP_DRAW;
        end
        sp_fetch_cnt <= sp_fetch_cnt + 3'd1;
      end

      SP_DRAW: begin
        if (sp_pix != 3'd0 && !draw_x[8]) begin   // pen 0 transparent, clip at 255
          lb_waddr <= { ~wr_bank, draw_x[7:0] };
          lb_wdata <= { 2'b0, sp_color, sp_pix };
          lb_we_hi <= sp_pri;
          lb_we_lo <= ~sp_pri;
        end
        if (sp_px == 5'd15) begin
          // second tile of a 16x32 sprite?
          if (!sp_second && sp_multi && ({1'b0, render_y} - {1'b0, sp_sy1}) < 9'd16) begin
            sp_code_cur  <= sp_code1;
            sp_ly        <= sp_fy ? (4'd15 - (render_y - sp_sy1)) : (render_y - sp_sy1);
            sp_second    <= 1'b1;
            sp_fetch_cnt <= 3'd0;
            sp_st        <= SP_FETCH;
          end else if (sp_slot == 10'd511) begin
            sp_st <= SP_DONE;
          end else begin
            sp_slot <= sp_slot + 10'd1;
            sp_st   <= SP_SCAN0;
          end
        end
        sp_px <= sp_px + 5'd1;
      end

      default: ; // SP_DONE - idle until the next line
    endcase
  end
end

//--------------------------------------------------------------------------
// Composite (MAME screen_update_liberate / screen_update_boomrang order)
//--------------------------------------------------------------------------
reg [5:0] pen;
always @* begin
  if (is_prosport) begin
    pen = pro_bg_pen;
    if (fg_pen    != 6'd32) pen = fg_pen;
    if (sp_lo_pen != 6'd32) pen = sp_lo_pen;
  end else if (is_liberate) begin
    pen = bg_disable ? 6'd32 : bg_pen_val;
    if (sp_lo_pen != 6'd32) pen = sp_lo_pen;
    if (fg_pen    != 6'd32) pen = fg_pen;
  end else begin
    if (bg_disable)         pen = 6'd32;
    else if (bg_l1_hit)     pen = bg_pen_val;
    else                    pen = 6'd32;

    if (sp_hi_pen != 6'd32) pen = sp_hi_pen;
    if (bg_l0_hit)          pen = bg_pen_val;
    if (sp_lo_pen != 6'd32) pen = sp_lo_pen;
    if (fg_pen    != 6'd32) pen = fg_pen;
  end
  if (is_liberate && !frame_valid) pen = 6'd32;
end

reg [5:0] pen_r;
always @(posedge clk_sys)
  if (dot == 3'd6) pen_r <= pen;

wire [3:0] prom_red, prom_green, prom_blue;
palette u_pal(
  .clk(clk_sys),
  .prom_wr(prom_wr),
  .prom_addr(prom_addr),
  .prom_data(prom_data),
  .pen(pen_r),
  .red(prom_red), .green(prom_green), .blue(prom_blue)
);

wire [7:0] pro_pal_raw = pro_palette[pen_r[4:0]];
wire [7:0] pro_pal_inv = ~pro_pal_raw;
// Pro Sports uses the same inverted BGR233 resistor coding represented by
// MAME's palette_device::write8. Convert with pal3bit/pal2bit-equivalent
// weights instead of the old MSB replication, which produced coarse
// 0,1,2,3,C,D,E,F and 0,3,C,F levels rather than the PCB's
// 0,2,4,6,9,B,D,F and 0,5,A,F ladders.
wire [3:0] pro_red   = {pro_pal_inv[2:0], pro_pal_inv[2]};
wire [3:0] pro_green = {pro_pal_inv[5:3], pro_pal_inv[5]};
wire [3:0] pro_blue  = {pro_pal_inv[7:6], pro_pal_inv[7:6]};

assign red   = is_prosport ? ((pen_r >= 6'd32) ? 4'd0 : pro_red)   : prom_red;
assign green = is_prosport ? ((pen_r >= 6'd32) ? 4'd0 : pro_green) : prom_green;
assign blue  = is_prosport ? ((pen_r >= 6'd32) ? 4'd0 : pro_blue)  : prom_blue;

endmodule
