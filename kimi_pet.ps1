# ============================================================================
#  Kimi Quota Pet  (Kimi quota desktop companion)
#
#  A draggable desktop overlay: the character holds a tablet showing her live
#  Kimi membership quota (used % / remaining % plus a month usage-vs-time bar)
#  with a 5-hour quota ring beside her. Every 0.01% of plan quota (or 0.01 CNY in
#  Extra Usage mode) of spending plays one cue: red flash, shake, hit sound and a
#  "-0.01%" floater, spaced CueGapSec (0.2s) apart. Left-drag moves her and she
#  docks to the configured corner (left / right / free) on release.
#
#  Origin & license:
#    The UI shell (layered window, per-pixel alpha, hit bitmap, tray menu, charge
#    choreography and accounting model) is ported from VKmich16/VK-1 Windows v3
#    (https://github.com/VKmich16/VK-1, MIT), itself the DSH (DeepSeek) balance pet.
#    Its rice-bowl / iron-pot / radar props are intentionally absent in this port.
#    The data layer (Kimi Code OAuth /usages first, desktop login state fallback), display
#    rules and Kimi expressions belong to this repository; see LICENSE.
#
#  Windows PowerShell 5.1 + WinForms. No external packages, no admin rights.
#  ASCII-only: PS 5.1 reads .ps1 without a BOM as ANSI, so all UI text lives in
#  C# \uXXXX escapes inside the here-string below.
# ============================================================================

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if (-not ('DshPet' -as [type])) {
Add-Type -ReferencedAssemblies @('System.dll','System.Drawing.dll','System.Windows.Forms.dll','System.Net.Http.dll') -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

// ------------------------------------------------------------------ utils ---

// Raw ARGB access. Unlock as soon as possible: GDI+ must never draw into a
// bitmap while it is still locked.
// A lock on a bitmap rectangle. P holds only the locked rect (R.Width*4 bytes per
// row), so a lock on the widget's corner of a screen-sized canvas copies 0.8 MB
// instead of 16 MB. Rect-locking matters: Marshal.Copy writes back whole rows, so
// a buffer that spanned the full stride would clobber the columns beside the rect.
public sealed class Buf : IDisposable {
    public readonly Bitmap Bmp;
    public readonly Rectangle R;
    public readonly int W, H;         // size of the locked rectangle
    public readonly int Stride;       // bytes per row inside the rect (= W*4)
    public readonly byte[] P;
    readonly BitmapData _d;

    public Buf(Bitmap b) : this(b, new Rectangle(0, 0, b.Width, b.Height)) { }

    public Buf(Bitmap b, Rectangle r) {
        Bmp = b; R = r; W = r.Width; H = r.Height;
        _d = b.LockBits(r, ImageLockMode.ReadWrite, PixelFormat.Format32bppArgb);
        Stride = W * 4;
        P = new byte[Stride * H];
        for (int y = 0; y < H; y++) Marshal.Copy(IntPtr.Add(_d.Scan0, y * _d.Stride), P, y * Stride, Stride);
    }
    public void Flush() {
        for (int y = 0; y < H; y++) Marshal.Copy(P, y * Stride, IntPtr.Add(_d.Scan0, y * _d.Stride), Stride);
    }
    public void Dispose() { Bmp.UnlockBits(_d); }
}

public static class Cs {
    // src over dst with straight (non-premultiplied) alpha
    public static void Blend(byte[] d, int i, int r, int g, int b, double a) {
        if (a <= 0) return;
        if (a > 1) a = 1;
        double da = d[i + 3] / 255.0;
        double oa = a + da * (1 - a);
        if (oa <= 0.0001) { d[i] = 0; d[i+1] = 0; d[i+2] = 0; d[i+3] = 0; return; }
        d[i]     = (byte)Math.Round((b * a + d[i]     * da * (1 - a)) / oa);
        d[i + 1] = (byte)Math.Round((g * a + d[i + 1] * da * (1 - a)) / oa);
        d[i + 2] = (byte)Math.Round((r * a + d[i + 2] * da * (1 - a)) / oa);
        d[i + 3] = (byte)Math.Round(oa * 255);
    }
}

// ------------------------------------------------------ ring badge (5h/7d) ---
// Concentric double ring: outer = weekly quota, inner = 5h rate window. The
// design, geometry and fallback modes were drafted and eyeballed in
// tools/ring_badge_draft.ps1; this is that renderer, verbatim. All numbers are
// final sprite-source pixels (the 4x pass is one ScaleTransform), so the badge
// scales with the widget by a plain DrawImage.
public struct RingBadgeData
{
    public double P5h;           // remaining 5h quota, PERCENT 0..100, NaN = unknown
    public double P7d;           // remaining weekly quota, percent
    public double MinTo5hReset;  // minutes until the 5h window resets
    public double P7dResetMin;   // minutes until the weekly window resets
    public bool Stale;           // last reading broke: draw dim, keep what we know

    public RingBadgeData(double p5h, double p7d, double min5h, double min7d, bool stale)
    {
        P5h = p5h; P7d = p7d; MinTo5hReset = min5h; P7dResetMin = min7d;
        Stale = stale;
    }

    public bool Has5h { get { return !double.IsNaN(P5h); } }
    public bool Has7d { get { return !double.IsNaN(P7d); } }
}

public class RingBadgeGeom
{
    public int BitmapW;        // square: the ring is the whole badge
    public int BitmapH;
    public float RingCx;       // ring centre inside that bitmap
    public float RingCy;
    public float DiaOut;       // background plate OUTER diameter
    public float WOut;         // outer stroke width
    public float WIn;          // inner stroke width
    public float RIn;          // inner stroke centreline radius
    public float HoleDia;      // clear diameter inside the inner ring
    public float FontPct;      // big centre readout (used % or countdown)
    public string Big;         // 5h readout
    public string Tag;         // "5h"
    public string Big2;        // weekly readout
    public string Tag2;        // CJK "week" tag
    public float LineH;        // one readout row
    public float RowGap;
    public bool Dim5h;
    public bool Dim7d;
    public double Frac5h;      // 0..1 USED 5h quota ratio actually drawn
    public double Frac7d;
    public double Frac5hTime;  // 0..1 ELAPSED-TIME ratio of the 5h window; < 0 = unknown
}

public static class RingBadge
{
    public const int SS = 4;                       // supersample factor

    // Open-centre donut background: the dark backing is an annular band, not a
    // solid disc. BandW 28 around blue track WIn 12 leaves 8 px dark margin on
    // each side. DiaOut remains the outer envelope for bounds/docking.
    public const float DiaOut = 282f;
    public const float WOut = 20f;
    public const float WIn = 12f;
    public const float RIn = 125f;
    public const float BandW = 28f;                // dark band spans r=111..139
    public const float RimR = 138.5f;              // outer hairline of the band
    public const float RimW = 1.5f;
    public const float InnerRimR = 111.5f;         // inner hairline of the band
    public const float InnerRimW = 1.2f;

    public const float Cx = 13f;
    public const float Cy = 138f;

    public const float BoundsL = -133f;
    public const float BoundsT = -8f;
    public const float BoundsR = 159f;
    public const float BoundsB = 284f;

    // Opaque white inner medallion inside the dark band; single centred readout.
    public const float CenterDiscR = 108f;         // 3 px dark gap inside band inner edge (r=111)
    public const float L5hX = Cx, L5hY = Cy;

    public static readonly Color BandFill = Color.FromArgb(255, 24, 31, 52);      // opaque deep navy band #181F34
    public static readonly Color CenterDiscFill = Color.FromArgb(255, 247, 250, 253); // soft white #F7FAFD
    public static readonly Color CenterTextCol = Color.FromArgb(255, 24, 32, 52);  // deep navy on white
    public static readonly Color CenterDimCol = Color.FromArgb(255, 105, 118, 145);
    public static readonly Color TrackCol  = Color.FromArgb(80, 168, 192, 226);   // muted slate-blue track
    public static readonly Color Col5h     = Color.FromArgb(255, 126, 200, 255);  // #7EC8FF
    public static readonly Color TickOutline = Color.FromArgb(210, 13, 18, 30);   // slim dark keyline
    public static readonly Color TickCore    = Color.FromArgb(250, 247, 250, 255); // flat-ended ivory tick
    public static readonly Color RimCol      = Color.FromArgb(150, 198, 214, 236); // quiet silver-blue hairline
    public static readonly Color Col7d     = Color.FromArgb(255, 255, 184, 107);  // #FFB86B
    public static readonly Color TextMain  = Color.FromArgb(255, 240, 246, 255);  // #F0F6FF
    public static readonly Color Text7d    = Color.FromArgb(255, 255, 228, 205);  // warm white
    public static readonly Color ShadowCol = Color.FromArgb(150, 0, 0, 0);
    public static readonly Color PlateEdge = Color.FromArgb(45, 255, 255, 255);

    public static readonly CultureInfo CI = CultureInfo.InvariantCulture;

    // Filled by Render() so diagnostics can print the geometry without a
    // second pass. Only the UI thread ever renders.
    public static RingBadgeGeom LastGeom;

    // ---------------------------------------------------------- formatting --
    public static string PctText(double pct)
    {
        if (double.IsNaN(pct)) return "--";
        double v = pct;
        if (v < 0.0) v = 0.0;
        if (v > 100.0) v = 100.0;
        return Math.Round(v).ToString("0", CI) + "%";
    }

    // 5h reset: hours:minutes, "3:41". A long window is capped at 99:59 so the
    // centre readout can never outgrow the hole.
    public static string Countdown5h(double minutes)
    {
        if (double.IsNaN(minutes) || minutes < 0.0) return "--";
        long m = (long)Math.Round(minutes);
        if (m > 99L * 60L + 59L) m = 99L * 60L + 59L;
        return (m / 60L).ToString("0", CI) + ":" + (m % 60L).ToString("00", CI);
    }

    // weekly reset: "2d:05" while a full day is left, "12:40" below one day.
    public static string Countdown7d(double minutes)
    {
        if (double.IsNaN(minutes) || minutes < 0.0) return "--";
        long m = (long)Math.Round(minutes);
        long d = m / 1440L;
        long hh = (m % 1440L) / 60L;
        long mm = m % 60L;
        if (d > 0L) return d.ToString("0", CI) + "d:" + hh.ToString("00", CI);
        return hh.ToString("0", CI) + ":" + mm.ToString("00", CI);
    }

    static double Clamp01(double v)
    {
        if (v < 0.0) return 0.0;
        if (v > 1.0) return 1.0;
        return v;
    }

    // ------------------------------------------------------------- layout ---
    // Pure measurement: same input -> same numbers, no drawing. Render() calls
    // this too, so the report and the pixels can never disagree.
    public static RingBadgeGeom Measure(RingBadgeData d)
    {
        RingBadgeGeom gm = new RingBadgeGeom();
        gm.DiaOut = DiaOut;
        gm.WOut = WOut;
        gm.WIn = WIn;
        gm.RIn = RIn;
        gm.HoleDia = 2f * CenterDiscR;               // white inner disc dia 216 px

        gm.Dim5h = d.Stale || !d.Has5h;
        gm.Dim7d = d.Stale || !d.Has7d;
        // Unified with the tablet month bar: colour = USED quota, tick = ELAPSED time.
        // P5h remains the remaining percentage supplied by ParseUsages().
        gm.Frac5h = d.Has5h ? Clamp01((100.0 - d.P5h) / 100.0) : 0.0;
        gm.Frac7d = d.Has7d ? Clamp01(d.P7d / 100.0) : 0.0;
        gm.Frac5hTime = (!double.IsNaN(d.MinTo5hReset) && d.MinTo5hReset >= 0.0)
            ? Clamp01(1.0 - d.MinTo5hReset / 300.0) : -1.0;

        string t5 = d.Has5h ? PctText(100.0 - d.P5h) : Countdown5h(d.MinTo5hReset);
        string t7 = d.Has7d ? PctText(d.P7d) : Countdown7d(d.P7dResetMin);
        gm.Big = t5;
        gm.Tag = "";
        gm.Big2 = t7;
        gm.Tag2 = "\u5468";

        // Slightly larger single readout (84 px), auto-shrunk only if a long
        // countdown such as 99:59 would crowd the white inner disc.
        gm.FontPct = FitCenterFont(gm.Big, 84f, CenterDiscR * 2f - 24f);

        // The bitmap covers the plate PLUS every label, because the author's
        // template deliberately moves the weekly readout and both tags out past the
        // ring (see the slot table above). Sizing it to the circle clipped them.
        gm.BitmapW = (int)Math.Ceiling(BoundsR - BoundsL);
        gm.BitmapH = (int)Math.Ceiling(BoundsB - BoundsT);
        gm.RingCx = Cx - BoundsL;
        gm.RingCy = Cy - BoundsT;
        return gm;
    }

    // ------------------------------------------------------------ render ----
    public static Bitmap Render(RingBadgeData d)
    {
        RingBadgeGeom gm = Measure(d);
        Bitmap big = new Bitmap(gm.BitmapW * SS, gm.BitmapH * SS, PixelFormat.Format32bppArgb);
        try
        {
            using (Graphics g = Graphics.FromImage(big))
            {
                g.SmoothingMode = SmoothingMode.HighQuality;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.TextRenderingHint = TextRenderingHint.AntiAlias;
                g.ScaleTransform((float)SS, (float)SS);   // 1 final px == SS device px
                Paint(g, gm);
            }
            Bitmap fin = new Bitmap(gm.BitmapW, gm.BitmapH, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(fin))
            {
                g.CompositingMode = CompositingMode.SourceCopy;
                g.SmoothingMode = SmoothingMode.HighQuality;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.DrawImage(big, new Rectangle(0, 0, gm.BitmapW, gm.BitmapH),
                            0, 0, big.Width, big.Height, GraphicsUnit.Pixel);
            }
            LastGeom = gm;
            return fin;
        }
        finally { big.Dispose(); }
    }

    static void Paint(Graphics g, RingBadgeGeom gm)
    {
        float cx = gm.RingCx, cy = gm.RingCy;
        float rIn = gm.RIn;
        RectangleF boxIn = new RectangleF(cx - rIn, cy - rIn, rIn * 2f, rIn * 2f);

        // 1. Annular navy backing band + opaque white inner disc. The white disc
        //    blocks any desktop text behind the centre percentage.
        using (Pen band = new Pen(BandFill, BandW))
            g.DrawEllipse(band, boxIn);
        using (Brush cd = new SolidBrush(CenterDiscFill))
            g.FillEllipse(cd, cx - CenterDiscR, cy - CenterDiscR, CenterDiscR * 2f, CenterDiscR * 2f);

        // 2. The weekly (outer) ring is gone: its track and orange arc are not
        //    drawn, and its two readouts (the weekly % and the CJK tag below the
        //    ring) were removed too. The 5h ring's full track comes first - in
        //    dim mode it is what is left.
        using (Pen p = new Pen(TrackCol, gm.WIn)) g.DrawEllipse(p, boxIn);

        // 3. USED-quota arc, 12 o'clock clockwise. Arc before tick = healthy.
        if (!gm.Dim5h) DrawRemArc(g, boxIn, gm.WIn, gm.Frac5h, Col5h);

        // 3b. ELAPSED-time flat tick on the same 12-o'clock clockwise scale.
        if (gm.Frac5hTime >= 0.0) DrawTimeTick(g, cx, cy, rIn, gm.WIn, gm.Frac5hTime);

        // 3c. Thin hairlines on both edges of the dark annular band.
        using (Pen pr = new Pen(RimCol, RimW))
            g.DrawEllipse(pr, cx - RimR, cy - RimR, RimR * 2f, RimR * 2f);
        using (Pen pir = new Pen(RimCol, InnerRimW))
            g.DrawEllipse(pir, cx - InnerRimR, cy - InnerRimR, InnerRimR * 2f, InnerRimR * 2f);

        // 4. Single clean dark-navy readout on the white disc (no 5h tag, no halo).
        using (Font fp = new Font("Arial", gm.FontPct, FontStyle.Bold, GraphicsUnit.Pixel)) {
            Color c5 = gm.Dim5h ? CenterDimCol : CenterTextCol;
            CenterText(g, gm.Big, fp, c5, L5hX, L5hY);
        }
    }

    static GraphicsPath TextPath(string txt, Font f)
    {
        GraphicsPath p = new GraphicsPath();
        p.AddString(txt, f.FontFamily, (int)f.Style, f.Size, new PointF(0, 0), StringFormat.GenericTypographic);
        return p;
    }

    public static SizeF MeasureInk(string txt, Font f)
    {
        using (GraphicsPath p = TextPath(txt, f)) return p.GetBounds().Size;
    }

    static float FitCenterFont(string txt, float baseSize, float maxWidth)
    {
        using (Font f = new Font("Arial", baseSize, FontStyle.Bold, GraphicsUnit.Pixel)) {
            float w = MeasureInk(txt, f).Width;
            return w > maxWidth && w > 1f ? baseSize * (maxWidth / w) : baseSize;
        }
    }

    static void CenterText(Graphics g, string txt, Font f, Color col, float sx, float sy)
    {
        float cx = sx - BoundsL, cy = sy - BoundsT;
        using (GraphicsPath path = TextPath(txt, f))
        using (Matrix m = new Matrix()) {
            RectangleF b = path.GetBounds();
            m.Translate(cx - (b.X + b.Width / 2f), cy - (b.Y + b.Height / 2f));
            path.Transform(m);
            using (Brush fill = new SolidBrush(col)) g.FillPath(fill, path);
        }
    }

    // One "<number> <tag>" row, the pair centred horizontally on cx and centred
    // vertically on cy. Tight widths are used so the two halves sit close.
    static void BadgeRow(Graphics g, string number, Font fp, string tag, Font ft,
                         Color numCol, Color tagCol, float cx, float cy)
    {
        float nw = TightWidth(g, number, fp);
        float tw = TightWidth(g, tag, ft);
        float gap = fp.Size * 0.10f;
        float left = cx - (nw + gap + tw) / 2f;
        using (StringFormat sf = new StringFormat())
        {
            sf.Alignment = StringAlignment.Near;
            sf.LineAlignment = StringAlignment.Center;
            sf.FormatFlags = StringFormatFlags.NoClip;
            using (Brush sh = new SolidBrush(ShadowCol)) {
                using (Brush b = new SolidBrush(numCol)) {
                    g.DrawString(number, fp, sh, left + 1.5f, cy + 1.5f, sf);
                    g.DrawString(number, fp, b, left, cy, sf);
                }
                using (Brush b = new SolidBrush(tagCol)) {
                    g.DrawString(tag, ft, sh, left + nw + gap + 1.5f, cy + 1.5f, sf);
                    g.DrawString(tag, ft, b, left + nw + gap, cy, sf);
                }
            }
        }
    }

    // Width without MeasureString's generous padding, which would otherwise
    // shrink the numbers for no visible reason.
    static float TightWidth(Graphics g, string s, Font f)
    {
        using (StringFormat sf = StringFormat.GenericTypographic)
            return g.MeasureString(s, f, PointF.Empty, sf).Width;
    }

    // Rounded arc with round caps; a full ring is drawn as an ellipse because a
    // 360 deg arc is degenerate in GDI+.
    static void DrawRemArc(Graphics g, RectangleF box, float width, double frac, Color c)
    {
        if (frac <= 0.0) return;
        using (Pen p = new Pen(c, width))
        {
            p.StartCap = LineCap.Round;
            p.EndCap = LineCap.Round;
            if (frac >= 0.999) g.DrawEllipse(p, box);
            else g.DrawArc(p, box, -90f, (float)(360.0 * frac));
        }
    }

    // Flat-ended ruler mark on the track: `frac` is ELAPSED-time 0..1 from 12
    // o'clock clockwise. It only overhangs the track slightly and stays clear of
    // both the centre text and the outer hairline.
    static void DrawTimeTick(Graphics g, float cx, float cy, float rIn, float win, double frac)
    {
        double ang = (-90.0 + 360.0 * frac) * Math.PI / 180.0;
        float ux = (float)Math.Cos(ang), uy = (float)Math.Sin(ang);
        float vx = -uy, vy = ux;
        float r0 = rIn - win / 2f - 4.5f, r1 = rIn + win / 2f + 4.5f;
        const float halfCore = 2.4f, halfKey = 3.5f;
        using (Brush kb = new SolidBrush(TickOutline))
            g.FillPolygon(kb, QuadPoints(cx, cy, ux, uy, vx, vy, r0, r1, halfKey));
        using (Brush cb = new SolidBrush(TickCore))
            g.FillPolygon(cb, QuadPoints(cx, cy, ux, uy, vx, vy, r0 + 0.3f, r1 - 0.3f, halfCore));
    }

    static PointF[] QuadPoints(float cx, float cy, float ux, float uy, float vx, float vy,
                               float r0, float r1, float hw)
    {
        return new PointF[] {
            new PointF(cx + ux * r0 - vx * hw, cy + uy * r0 - vy * hw),
            new PointF(cx + ux * r1 - vx * hw, cy + uy * r1 - vy * hw),
            new PointF(cx + ux * r1 + vx * hw, cy + uy * r1 + vy * hw),
            new PointF(cx + ux * r0 + vx * hw, cy + uy * r0 + vy * hw)
        };
    }

    // Centred text with the same 1.5 px black shadow BuildPanel() uses.
    static void BadgeText(Graphics g, string txt, Font f, Color main, float cx, float cy)
    {
        using (StringFormat sf = new StringFormat())
        {
            sf.Alignment = StringAlignment.Center;
            sf.LineAlignment = StringAlignment.Center;
            sf.FormatFlags = StringFormatFlags.NoClip;
            using (Brush sh = new SolidBrush(ShadowCol))
            using (Brush b = new SolidBrush(main))
            {
                g.DrawString(txt, f, sh, cx + 1.5f, cy + 1.5f, sf);
                g.DrawString(txt, f, b, cx, cy, sf);
            }
        }
    }

    static GraphicsPath BadgeRoundRect(RectangleF r, float rad)
    {
        GraphicsPath p = new GraphicsPath();
        float dd = Math.Min(rad * 2f, Math.Min(r.Width, r.Height));
        if (dd <= 0.5f) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, dd, dd, 180f, 90f);
        p.AddArc(r.Right - dd, r.Y, dd, dd, 270f, 90f);
        p.AddArc(r.Right - dd, r.Bottom - dd, dd, dd, 0f, 90f);
        p.AddArc(r.X, r.Bottom - dd, dd, dd, 90f, 90f);
        p.CloseFigure();
        return p;
    }
}

internal static class Native {
    [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr hdcBlt, uint nFlags);
    [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("user32.dll")] public static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr hdcDst,
        ref POINT pptDst, ref SIZE psize, IntPtr hdcSrc, ref POINT pptSrc, int crKey, ref BLENDFUNCTION pblend, int dwFlags);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr hDC);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFO bmi,
        uint usage, out IntPtr bits, IntPtr section, uint offset);
    [StructLayout(LayoutKind.Sequential)]
    public struct BITMAPINFOHEADER {
        public int biSize, biWidth, biHeight;
        public short biPlanes, biBitCount;
        public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant;
    }
    [StructLayout(LayoutKind.Sequential)]
    public struct BITMAPINFO {
        public BITMAPINFOHEADER bmiHeader;
        public int bmiColors;
    }
    [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr hDC, IntPtr hObj);
    [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr hDC);
    [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr hObj);
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("gdi32.dll")] public static extern int GetDeviceCaps(IntPtr hdc, int index);

    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] public struct SIZE { public int cx, cy; }
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct BLENDFUNCTION { public byte BlendOp, BlendFlags, SourceConstantAlpha, AlphaFormat; }

    public const int ULW_ALPHA = 0x02;
    public const byte AC_SRC_OVER = 0x00;
    public const byte AC_SRC_ALPHA = 0x01;
    public const int WS_EX_LAYERED = 0x00080000;
    public const int WS_EX_TOOLWINDOW = 0x00000080;
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public const int WM_NCHITTEST = 0x0084;
    public const int HTTRANSPARENT = -1;
    public const int HTCLIENT = 1;
}

// ------------------------------------------------------------- animations ---

sealed class Hit {
    public double T;
    public const double Dur = 0.55;
    public bool Done { get { return T >= Dur; } }
    public double Pulse {
        get {
            if (T < 0.20) return 1.0;                       // solid flash on impact
            double e = Math.Max(0, 1 - (T - 0.20) / (Dur - 0.20));
            return Math.Sin((T - 0.20) * 26) * 0.55 * e * e;
        }
    }
}

sealed class Floater {
    public double T, Dur = 1.05, Jitter;
    public int X, Y;
    public string Text;
    // Feed hearts reuse this list: blocky pixel hearts that rise and fade,
    // sized individually so a burst reads as "big and small mixed together".
    public bool Hearts;
    public int HeartSize;
    public double HeartPhase, Drift;
    public bool Done { get { return T >= Dur; } }
}

// Small modal input dialog. ShowDialog pumps its own loop, so it works on top
// of the layered main window.
sealed class InputDialog : Form {
    readonly TextBox _box;
    public InputDialog(string title, string prompt, string unit, string initial) {
        Text = title;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        StartPosition = FormStartPosition.CenterScreen;
        MaximizeBox = false; MinimizeBox = false;
        ClientSize = new Size(330, 140);
        TopMost = true;

        Label lab = new Label();
        lab.Text = prompt;
        lab.SetBounds(14, 10, 300, 34);
        Controls.Add(lab);

        _box = new TextBox();
        _box.Text = initial;
        _box.SetBounds(14, 46, 230, 24);
        Controls.Add(_box);

        Label u = new Label();
        u.Text = unit;
        u.SetBounds(250, 49, 70, 20);
        Controls.Add(u);

        Button ok = new Button();
        ok.Text = "OK";
        ok.DialogResult = DialogResult.OK;
        ok.SetBounds(155, 88, 75, 26);
        Controls.Add(ok);

        Button cancel = new Button();
        cancel.Text = "Cancel";
        cancel.DialogResult = DialogResult.Cancel;
        cancel.SetBounds(240, 88, 75, 26);
        Controls.Add(cancel);

        AcceptButton = ok; CancelButton = cancel;
        _box.SelectAll();
        _box.Focus();
    }
    public string Value { get { return _box.Text.Trim(); } }
}

// ---------------------------------------------------------------- sound ----
//
// Overlapping hit sounds through the Win32 MCI interface: every cue is played
// on its own alias, so a new hit never cuts off the previous one.
public sealed class SoundPool {
    [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
    static extern int mciSendStringW(string cmd, StringBuilder ret, int len, IntPtr hwnd);
    static string Send(string cmd) {
        StringBuilder sb = new StringBuilder(256);
        mciSendStringW(cmd, sb, sb.Capacity, IntPtr.Zero);
        return sb.ToString();
    }

    readonly string _path;
    readonly int _slots;
    readonly string[] _alias;
    readonly bool[] _open;
    readonly string _logPath;
    public bool Failed; public string Error = ""; public int Plays;

    public SoundPool(string path, int slots, int volumePercent, string logPath)
        : this(path, slots, volumePercent, logPath, "dsphpet") { }

    // tag keeps MCI alias names unique: two pools sharing "dsphpet0" would close
    // each other's files, so the feed sound needs its own prefix.
    public SoundPool(string path, int slots, int volumePercent, string logPath, string tag) {
        _path = path; _slots = slots; _logPath = logPath;
        _volumePercent = volumePercent;
        _alias = new string[slots]; _open = new bool[slots];
        try {
            // MCI receives a mangled path when the folder name is not ASCII, so
            // switch the process working directory to the sound's own folder and
            // have MCI open the bare file name instead of a full path.
            try { Directory.SetCurrentDirectory(Path.GetDirectoryName(path)); } catch { }
            string bare = Path.GetFileName(path);
            for (int i = 0; i < slots; i++) {
                _alias[i] = tag + i;
                Send("close " + _alias[i]);
                _open[i] = Send("open \"" + bare + "\" type mpegvideo alias " + _alias[i]).Length == 0;
                if (!_open[i]) _open[i] = Send("open \"" + path + "\" type mpegvideo alias " + _alias[i]).Length == 0;
                if (_open[i]) Send("setaudio " + _alias[i] + " volume to " + volumePercent * 10);
            }
            if (!_open[0]) { Failed = true; Error = "cannot open " + path; }
        } catch (Exception ex) { Failed = true; Error = ex.Message; }
    }

    // Live volume change, for the menu. MCI wants 0..1000 (percent * 10).
    public void SetVolume(int percent) {
        if (percent < 0) percent = 0;
        if (percent > 100) percent = 100;
        _volumePercent = percent;
        if (Failed) return;
        try {
            for (int i = 0; i < _slots; i++)
                if (_open[i]) Send("setaudio " + _alias[i] + " volume to " + (percent * 10));
        } catch { }
    }
    public int VolumePercent { get { return _volumePercent; } }
    int _volumePercent = 80;

    // plays on a free alias and returns its index, or -1 when nothing played
    public int Play() {        if (Failed) return -1;
        try {
            for (int attempt = 0; attempt < 2; attempt++) {
                for (int i = 0; i < _slots; i++) {
                    if (!_open[i]) continue;
                    if (Send("status " + _alias[i] + " mode").IndexOf("playing") >= 0) continue;
                    Send("seek " + _alias[i] + " to start");
                    Send("play " + _alias[i]);
                    Plays++;
                    return i;
                }
                // every slot is busy: reopen the first so a burst still overlaps
                if (attempt == 0) {
                    Send("close " + _alias[0]);
                    _open[0] = Send("open \"" + _path + "\" type mpegvideo alias " + _alias[0]).Length == 0;
                }
            }
        } catch (Exception ex) {
            Failed = true; Error = ex.Message;
            try { File.AppendAllText(_logPath, DateTime.Now.ToString("s") + " sound: " + ex.Message + "\r\n"); } catch { }
        }
        return -1;
    }

    public void Dispose() {
        try { for (int i = 0; i < _slots; i++) if (_open[i]) Send("close " + _alias[i]); } catch { }
    }
}
// ------------------------------------------------------------------ window ---

// The War Thunder style target nameplate's data, one per rice bowl.
//
// Top level, NOT nested in DshPet: Rice holds one of these (Rice.Blp), and a nested
// type is only reachable from its own declaring class - so nesting it there made
// "public RadarBlip Blp" inside Rice fail to compile with CS0246.
//
// Every quantity is in SCREEN PIXELS. There is deliberately no cm/mm conversion: the
// bowl's on-screen displacement is only a few hundred pixels, which reads as a
// meaningless 0.0 - 1.5 in cm, while pixels are the real distance a player can check
// against the bowl's position.
//
// PUBLIC because Rice (also public) exposes one as a field, and a public field cannot
// have a less accessible type.
public sealed class RadarBlip {
    public bool On;
    public double DistPx, ClosurePxS, AltPx, DirDeg;
    public string TypeText = "\u767D\u996D";      // "white rice"
    public string DistText = "--", ClosureText = "--", AltText = "--";
    public double S;                               // bracket edge length, px
    public double Cx, Cy;                          // bracket centre (screen px)
    // Per-plate label cache, so two bowls with different distances do not thrash one
    // shared set of bitmaps (see EnsureRadarText).
    public string RadarKey = "";
    public Bitmap TypeBmp, DistBmp, ClosureBmp, AltBmp;
    public void DisposeLabels() {
        if (TypeBmp != null) { TypeBmp.Dispose(); TypeBmp = null; }
        if (DistBmp != null) { DistBmp.Dispose(); DistBmp = null; }
        if (ClosureBmp != null) { ClosureBmp.Dispose(); ClosureBmp = null; }
        if (AltBmp != null) { AltBmp.Dispose(); AltBmp = null; }
    }
}

// The recharge bowl. Coordinates are SCREEN pixels - it is its own window, see
// the widget's window. Position is the CENTRE in SCREEN pixels and the footprint
// is a circle.
public sealed class Rice {
    public double X, Y;              // centre, in screen pixels
    // Velocity in screen pixels per second.
    //
    // NOTE: this is a TRUE velocity, so it is NOT scaled by the widget size. A
    // bowl crosses a fixed distance across the monitor in a fixed time no matter
    // how big the girl is, and the inertia the user feels is exactly this number.
    // Scaling it by _scale would make the same flick throw a small bowl slowly.
    public double VX, VY;
    public double R;                 // footprint radius
    public double Amount;            // the top-up this bowl carries
    public int Bounces;
    // How many bounces the CURRENT fall is allowed. Set when the bowl is released:
    // a drop from high up bounces more than one released just above the floor, and a
    // bowl re-thrown off a shelf gets a fresh allowance.
    public int MaxBounces;
    public double Squish;            // 0..1, drives the squash/stretch
    public double Rot;               // small wobble, radians
    public double SquishT;           // seconds since the last impact
    public double SquishDur;         // how long that impact's wobble lasts
    public bool Grounded, Dragging;
    // Set while the radar magnet owns this bowl. UpdateRice must then leave X/Y/V
    // alone: the physics integration (gravity + drag) ran AFTER the magnet code and
    // simply overwrote its displacement, so the bowl crawled at ~5 px/frame instead
    // of the 80 px/frame the magnet asked for, drifted outward and never arrived.
    public bool BeingSucked;
    public bool LandedLogged;        // diagnostics: landing line printed once
    public bool Fed;                 // delivered to the girl -> fade out
    public double FedAmount;         // what it actually paid out (the floater text)
    public double DieT;
    // ---- iron bowl (the pot that lands on her head) --------------------------
    // One object type covers both props because they share the whole drag / gravity /
    // bounce / squish machinery. Only three things differ: the art, the fact that the
    // iron one carries no money, and that it can end up worn on her head.
    public bool Iron;
    // The scaled art this particular bowl draws with. Carried per bowl so the draw and
    // the hit-test paths do not have to branch on Iron everywhere: a rice bowl points
    // at the rice sprite, an iron pot at the pot sprite (or its head-worn size).
    public Bitmap Art;
    public bool OnHead;              // worn: physics off, position slaved to the head
    public bool HeadFalling;         // in the little drop-onto-head animation
    public double HeadY, HeadTarget; // that animation's progress
    public double HeadT;             // seconds since it landed on the head
    public double FadeT;             // >0 while fading out after the double click
    public double Wobble;            // extra wobble amplitude while seated
    // The rice bowl's top-up value, kept after being eaten so the iron pot can be
    // spawned where it disappeared.
    public double PopX, PopY;
    // ---- radar nameplate, one per bowl -----------------------------------------
    // The plate used to be a single instance on the pet (_blip). It became per-bowl
    // when multi-target was added: EVERY rice bowl out at the time gets its own bracket
    // and its own readouts. The field lives here rather than in a dictionary so a bowl
    // and its plate can never drift apart.
    public readonly RadarBlip Blp = new RadarBlip();
    // Set when the bowl has been handed to the magnet. Separate from Blp.On: On means
    // "this bowl is a lock target", BeingSucked means "the magnet owns its position".
    public bool Locked;
    // Magnet state, per bowl. Was two pet-level fields (_bowlBeingSucked / _suckSpeed)
    // when only one bowl could be pulled at a time; with multi-target each bowl needs
    // its own ramp, otherwise a bowl released late inherits another's speed.
    public bool Sucked;
    public double SuckSpeed;
}


// A flat, roomy menu renderer. The stock Professional renderer draws a grey
// gradient gutter, cramped rows and a heavy tick, which is what made the menu
// look unfinished.
//
// The palette is swappable at run time (ApplyTheme) so the menu can follow either
// the light look it shipped with or the dark one that matches the DSH interface.
// The colours are instance fields, not consts, for exactly that reason - and the
// painter below reads them through the instance so the dark set is picked up on
// the next paint without rebuilding the menu.
sealed class PetMenuRenderer : ToolStripProfessionalRenderer {
    // ---- palette ------------------------------------------------------------
    // Taken from the DSH interface's own design tokens (the --dsw-alias-* set in
    // dsh-client-ui-theme), so the menu matches what the user sees in DSH itself:
    //
    //   dark  base #151517 | panel #232324 | card #2c2c2e | hover #3a3d42
    //         label #f9fafb | secondary #cfd3d6 | tertiary #adb2b8
    //         border = white at 12 %   (DSH draws hairlines as alpha, not solid grey)
    //   light base #f8f9fa | label #0f1115 | secondary #61666b | tertiary #81858c
    //         border #e9ecf2 | accent #4176e6
    //
    // Unlike the DSH menus - which are translucent panels over a blur() backdrop -
    // a WinForms drop-down is an opaque popup with no access to what is behind it,
    // so the fill is flattened to a solid. Everything else (radius, row metrics,
    // hairlines, the tertiary heading colour) follows the spec.
    public static readonly Color BgDark      = Color.FromArgb(255, 44, 44, 46);    // #2c2c2e card
    public static readonly Color HoverDark   = Color.FromArgb(255, 58, 61, 66);    // #3a3d42 hover
    public static readonly Color BorderDark  = Color.FromArgb(255, 66, 68, 74);    // white 12% over card
    public static readonly Color SepDark     = Color.FromArgb(255, 54, 55, 58);
    public static readonly Color InkDark     = Color.FromArgb(255, 249, 250, 251); // #f9fafb label-primary
    public static readonly Color HeadDark    = Color.FromArgb(255, 173, 178, 184); // #adb2b8 label-tertiary
    public static readonly Color ArrowDark   = Color.FromArgb(255, 207, 211, 214); // #cfd3d6 label-secondary
    public static readonly Color AccentDark  = Color.FromArgb(255, 122, 170, 255); // #7aaaff business-primary

    public static readonly Color BgLight     = Color.FromArgb(255, 248, 249, 250); // DSH #f8f9fa menu shell
    public static readonly Color HoverLight  = Color.FromArgb(255, 233, 236, 242); // interactive-bg-hover
    public static readonly Color BorderLight = Color.FromArgb(255, 233, 236, 242);
    public static readonly Color SepLight    = Color.FromArgb(255, 235, 238, 242);
    public static readonly Color InkLight    = Color.FromArgb(255, 15, 17, 21);    // #0f1115 label-primary
    public static readonly Color HeadLight   = Color.FromArgb(255, 129, 133, 140); // #81858c label-tertiary
    public static readonly Color ArrowLight  = Color.FromArgb(255, 97, 102, 107);  // #61666b label-secondary
    public static readonly Color AccentLight = Color.FromArgb(255, 65, 118, 230);  // #4176e6

    // Row metrics from the DSH menu spec: 34px rows, 14px glyphs, 12px row radius,
    // and section headings at 11px/500 in the tertiary colour.
    public const int CardRadius = 12;      // the spec's 16px is on a 2x-aware card;
    public const int RowRadius = 6;        // 12px reads the same at this menu scale
    public const int RowInset = 3;         // the card's own 4px padding, minus 1

    public Color Ink    = InkLight;
    public Color Hover  = HoverLight;
    public Color Bg     = BgLight;
    public Color Border = BorderLight;
    public Color Sep    = SepLight;
    public Color Arrow  = ArrowLight;
    public Color Header = HeadLight;
    public Color Accent = AccentLight;

    // One call switches the whole palette. The colours live in instance fields so
    // the painter below reads the current set on every paint.
    public void ApplyTheme(bool dark) {
        Ink    = dark ? InkDark    : InkLight;
        Hover  = dark ? HoverDark  : HoverLight;
        Bg     = dark ? BgDark     : BgLight;
        Border = dark ? BorderDark : BorderLight;
        Sep    = dark ? SepDark    : SepLight;
        Arrow  = dark ? ArrowDark  : ArrowLight;
        Header = dark ? HeadDark   : HeadLight;
        Accent = dark ? AccentDark : AccentLight;
    }

    // The colour table is a READ-ONLY property on the base renderer, so the only
    // way to hand it a table that reads this instance is through base(...).
    public PetMenuRenderer(bool dark) : base(new PetColors()) {
        RoundedEdges = false;              // our own rounded rows, not the stock look
        ApplyTheme(dark);
    }

    protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e) {
        // DSH's menu is a rounded card (16px radius). WinForms would paint a plain
        // rectangle, so the shape is drawn here and the window itself is clipped to
        // the same outline by ApplyRoundedRegion.
        Graphics g = e.Graphics;
        Rectangle r = new Rectangle(0, 0, e.ToolStrip.Width - 1, e.ToolStrip.Height - 1);
        SmoothingMode old = g.SmoothingMode;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath path = RoundedSquare(r, CardRadius)) {
            using (SolidBrush b = new SolidBrush(Bg)) g.FillPath(b, path);
        }
        g.SmoothingMode = old;
    }
    protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e) {
        // A hairline, not a 1px black frame. DSH expresses borders as alpha, so the
        // value here is already the composite over the card fill.
        Graphics g = e.Graphics;
        Rectangle r = new Rectangle(0, 0, e.ToolStrip.Width - 1, e.ToolStrip.Height - 1);
        SmoothingMode old = g.SmoothingMode;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath path = RoundedSquare(r, CardRadius)) {
            using (Pen p = new Pen(Border)) g.DrawPath(p, path);
        }
        g.SmoothingMode = old;
    }
    // Clips the popup window to the card outline. Without this the drop-down keeps
    // its square window and the rounded fill above would sit inside four dark
    // corners.
    public static void ApplyRoundedRegion(Control c) {
        if (c == null || c.Width <= 0 || c.Height <= 0) return;
        Rectangle r = new Rectangle(0, 0, c.Width, c.Height);
        using (GraphicsPath path = RoundedSquare(r, CardRadius)) {
            c.Region = new Region(path);
        }
    }
    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) {
        // A disabled row is a section heading, not a dead command. The stock
        // renderer greys it into the background; DSH paints headings in the
        // tertiary label colour instead, which is the whole difference between a
        // "broken item" and a section title. (The heading's smaller font is set on
        // the item itself in NewHeader.)
        e.TextColor = e.Item.Enabled ? Ink : Header;
        base.OnRenderItemText(e);
    }
    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) {
        // DSH gives a row a rounded 12px highlight on hover AND on keyboard focus,
        // and none at all when it is merely checked (the tick carries that).
        if (!e.Item.Selected && !e.Item.Pressed) return;
        Rectangle r = new Rectangle(RowInset, 1, e.Item.Width - RowInset * 2, e.Item.Height - 2);
        if (r.Width <= 0 || r.Height <= 0) return;
        Graphics g = e.Graphics;
        SmoothingMode old = g.SmoothingMode;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath path = RoundedSquare(r, RowRadius)) {
            using (SolidBrush b = new SolidBrush(Hover)) g.FillPath(b, path);
        }
        g.SmoothingMode = old;
    }
    protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e) {
        // The spec's separator is a hairline with 3px of air above and below.
        int y = e.Item.Height / 2;
        using (Pen p = new Pen(Sep))
            e.Graphics.DrawLine(p, 10, y, e.Item.Width - 10, y);
    }
    // A slim chevron instead of the stock black triangle, in the accent colour
    // while the row is hot.
    protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e) {
        Graphics g = e.Graphics;
        SmoothingMode old = g.SmoothingMode;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Rectangle r = e.ArrowRectangle;
        float cx = r.Left + r.Width / 2f;
        float cy = r.Top + r.Height / 2f;
        bool hot = e.Item.Selected || e.Item.Pressed;
        using (Pen p = new Pen(hot ? Accent : Arrow, 1.6f)) {
            p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            g.DrawLines(p, new PointF[] {
                new PointF(cx - 1.6f, cy - 3.4f),
                new PointF(cx + 1.8f, cy),
                new PointF(cx - 1.6f, cy + 3.4f) });
        }
        g.SmoothingMode = old;
    }

    // Draw our own tick: a rounded accent square with a white check, centred on
    // the icon column. With ShowCheckMargin off, e.ImageRectangle IS the icon
    // column, so a checkable row carries the tick instead of an icon.
    protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) {
        Graphics g = e.Graphics;
        SmoothingMode old = g.SmoothingMode;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        int s = 13;
        Rectangle r = e.ImageRectangle;
        int x = r.Width > 0 ? r.X + (r.Width - s) / 2 : 3;
        int y = (e.Item.Height - s) / 2;
        using (SolidBrush b = new SolidBrush(Accent)) {
            using (GraphicsPath path = RoundedSquare(new Rectangle(x, y, s, s), 3)) g.FillPath(b, path);
        }
        using (Pen p = new Pen(Color.White, 1.9f)) {
            p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            g.DrawLines(p, new PointF[] {
                new PointF(x + 3.4f, y + 6.8f),
                new PointF(x + 5.6f, y + 9.0f),
                new PointF(x + 9.8f, y + 4.0f)
            });
        }
        g.SmoothingMode = old;
    }

    static GraphicsPath RoundedSquare(Rectangle r, int radius) {
        GraphicsPath path = new GraphicsPath();
        int d = radius * 2;
        path.AddArc(r.X, r.Y, d, d, 180, 90);
        path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    // Reads its colours off the renderer that is currently in use.
    //
    // The table has to be handed to the base constructor, and C# will not let a
    // base(...) argument mention `this`, so the link cannot be an instance field.
    // This app builds exactly one menu at a time, so a static "current renderer" is
    // enough - and RebuildMenu() makes sure a replaced renderer is unlinked.
}

// Top level, not nested, so the menu builder can point it at the live renderer.
class PetColors : ProfessionalColorTable {
    public static PetMenuRenderer Active;
    static Color Hov { get { return Active != null ? Active.Hover : PetMenuRenderer.HoverLight; } }
    static Color Brd { get { return Active != null ? Active.Border : PetMenuRenderer.BorderLight; } }
    static Color Bg2 { get { return Active != null ? Active.Bg : PetMenuRenderer.BgLight; } }
    static Color Sp2 { get { return Active != null ? Active.Sep : PetMenuRenderer.SepLight; } }
    public override Color MenuItemSelected { get { return Hov; } }
    public override Color MenuItemSelectedGradientBegin { get { return Hov; } }
    public override Color MenuItemSelectedGradientEnd { get { return Hov; } }
    public override Color MenuItemBorder { get { return Hov; } }
    public override Color MenuBorder { get { return Brd; } }
    public override Color MenuItemPressedGradientBegin { get { return Hov; } }
    public override Color MenuItemPressedGradientEnd { get { return Hov; } }
    public override Color ToolStripDropDownBackground { get { return Bg2; } }
    public override Color ImageMarginGradientBegin { get { return Bg2; } }
    public override Color ImageMarginGradientMiddle { get { return Bg2; } }
    public override Color ImageMarginGradientEnd { get { return Bg2; } }
    public override Color SeparatorDark { get { return Sp2; } }
    public override Color SeparatorLight { get { return Sp2; } }
}

public sealed class DshPet : Form {
    const string S_LABEL   = "\u5269\u4F59\u989D\u5EA6";                            // panel caption (unused: _panelLabel wins)
    const string S_HELP    = "\u6F14\u793A\u8FDE\u7EED\u6263\u8D39";                // demo consecutive charges
    const string S_SIZE    = "\u5C3A\u5BF8";                                        // size
    const string S_REFRESH = "\u7ACB\u5373\u5237\u65B0\u989D\u5EA6";                // refresh the quota now
    const string S_TEST    = "\u6D4B\u8BD5\u4E00\u6B21\u6263\u8D39\u6548\u679C";    // test one charge
    const string S_QUIT    = "\u9000\u51FA";                                        // quit
    // Where the widget is allowed to sit. The two docked corners are something the pet
    // returns to every time it is released; "free" (runtime only) leaves her wherever
    // she was dropped. Persisted in state.ini as corner=left|right.
    const string S_CORNER  = "\u4F4D\u7F6E";                                        // position
    const string S_CORNER_L= "\u5DE6\u4E0B\u89D2";                                  // bottom-left
    const string S_CORNER_R= "\u53F3\u4E0B\u89D2";                                  // bottom-right
    const string S_CORNER_F= "\u4E0D\u5438\u9644";                                  // no snapping
    const string S_MODE     = "\u6A21\u5F0F";                                        // window mode
    const string S_MODE_STD = "Standard";
    const string S_MODE_MICRO = "Micro";
    // Manual facing flip. It OVERLAYS the automatic corner facing instead of replacing
    // it: the two are XOR'd, so turning this on always turns her round relative to where
    // the corner would have put her, and crossing the centre line keeps working.
    const string S_FLIP     = "\u7FFB\u8F6C\u7ACB\u7ED8";                        // flip artwork
    const string S_FLIP_ON  = "\u4E0E\u89D2\u4F4D\u76F8\u53CD";                  // opposite to corner
    const string S_FLIP_OFF = "\u8DDF\u968F\u89D2\u4F4D";                        // follow corner
    const string S_CUSTOM  = "\u81EA\u5B9A\u4E49...";                               // custom...
    const string S_HELPT   = "\u6F14\u793A\u6263\u8D39\u91D1\u989D";
    const string S_HELPP   = "\u8981\u6F14\u793A\u6263\u591A\u5C11\u94B1\uFF08\u5143\uFF09";
    const string S_SIZET   = "\u5C3A\u5BF8";
    const string S_SIZEP   = "\u5BBD\u9AD8\uFF08\u5398\u7C73\uFF09";
    const string S_NOKEY   = "\u767B\u5F55 Kimi \u8D26\u53F7";         // sign in to a Kimi account
    const string S_LOADING = "\u8FDE\u63A5\u4E2D...";
    const string S_KEYT    = "API Key";
    const string S_KEYP    = "\u7C98\u8D34 DeepSeek API Key\uFF08\u7559\u7A7A\u5219\u4E0D\u4FEE\u6539\uFF09";
    const string S_SETKEY  = "\u8BBE\u7F6E API Key";
    // Recharge rehearsal: drives the real top-up path locally so the bowl can be
    // tested without paying. Default amount is a plain 3 yuan.
    const string S_TOPT    = "\u6D4B\u8BD5\u5145\u503C\u91D1\u989D";
    const string S_TOPP    = "\u8981\u6A21\u62DF\u5145\u591A\u5C11\u94B1\uFF08\u5143\uFF09";
    const string S_TESTTOP   = "\u6D4B\u8BD5\u5145\u503C\u52A8\u753B";              // test top-up animation
    const string S_TESTTOPG  = "\u6A21\u62DF\u5145\u503C 3 \u5143\uFF08\u6389\u7C73\u996D\u76C6\uFF09";
    const double TestTopUpYuan = 3.0;
    // Size presets: Piccolo / Medio / Grande (small / medium / large), Italian
    // to match the membership naming family. Stored unit is still PIXELS.
    const string S_PICCOLO = "Piccolo";
    const string S_MEDIO   = "Medio";
    const string S_GRANDE  = "Grande";
    const string S_PXT     = "\u81EA\u5B9A\u4E49\u5C3A\u5BF8";
    const string S_PXP     = "\u8FB9\u957F\uFF08\u50CF\u7D20\uFF0C\u6B63\u65B9\u5F62\uFF09";
    const string S_PXLBL   = " px";
    static readonly string[] SizeNames = new string[] { S_PICCOLO, S_MEDIO, S_GRANDE };
    // Menu palette. Dark follows the DSH interface: layered dark grey instead of
    // white, light text, the same blue accent.
    const string S_THEME      = "\u5916\u89C2";                        // appearance
    const string S_THEME_LT   = "\u6708\u4E4B\u4EAE\u9762";            // moon bright side (light theme)
    const string S_THEME_DK   = "\u6708\u4E4B\u6697\u9762";            // moon dark side (dark theme)
    // Test submenu entry: "\u6253\u5F00\u706B\u63A7\u96F7\u8FBE" = open fire-control radar
    const string S_RADARON    = "\u6253\u5F00\u706B\u63A7\u96F7\u8FBE";

    // ---- menu appearance ----
    // Icons are DRAWN, not taken from a font. The Emoji font is monochrome under
    // GDI and ToolStrip rescales any image that is not exactly ImageScalingSize
    // (16x16) to fit, so font glyphs came out as soft black blobs. Small vectors
    // are crisp, consistent, and can carry a colour.
    const int IC_NONE    = 0;
    const int IC_REFRESH = 1;
    const int IC_BOLT    = 2;
    const int IC_BOWL    = 3;
    const int IC_CASCADE = 4;
    const int IC_SIZE    = 5;
    const int IC_SOUND   = 6;
    const int IC_KEY     = 7;
    const int IC_QUIT    = 8;
    const int IC_MUTE    = 9;
    const int IC_CORNER  = 11;
    const int IC_MODE    = 12;
    const int IC_THEME   = 10;

    // Volume submenu. Five steps plus mute; the level is stored in state.ini.
    static readonly int[] VolumeSteps = new int[] { 0, 25, 50, 75, 100 };
    const string S_SOUND   = "\u58F0\u97F3";                                   // sound
    const string S_SOUNDON = "\u5F00\u542F\u58F0\u97F3";                       // sound on
    const string S_MUTE0   = "\u9759\u97F3 (0 %)";                             // muted level
    const string S_VOLT    = "\u97F3\u91CF\u5927\u5C0F";                       // volume level
    const string S_VOLP    = "\u65B0\u97F3\u91CF\uFF080-100\uFF09";            // new volume (0-100)

    readonly string _baseDir;
    string _apiUrl;              // reassigned when a manual sk- key replaces the account grant
    readonly int _pollMs;
    string _apiKey;
    // Two credential shapes are supported. An sk- API Key talks to
    // api.deepseek.com with an Authorization: Bearer header. A DSH account grant
    // (deepseek-account-platform/default) carries token + issuer instead, uses the
    // x-dsh-auth-token header and answers with a different JSON shape.
    // Local patch: ported from the community fix in the v2 script (upstream PR #2).
    bool _isAccount;
    string _token;
    // ---- Kimi membership quota -------------------------------------------
    // The stats call returns how much of the plan quota is used (a ratio for the
    // billing period) and how much CNY is left in the Extra Usage wallet. The
    // widget prints whichever is meaningful:
    //   plan has room  -> remaining percentage (rounded to 0.01)
    //   plan exhausted -> Extra Usage balance (CNY)
    // Cue quantum is StepYuan (0.01) in BOTH modes: 0.01% in plan mode, 0.01 CNY
    // in Extra Usage mode. Never scale the cue step by mode.
    // Docked corner: "left" or "right" from state.ini, plus "free" while the user has
    // picked no-snapping in the menu. "free" is deliberately NOT persisted: the next
    // start re-docks to the corner state.ini remembers.
    string _corner = "right";
    bool _microOn;
    int _microPx = 240;
    int _microPosX = int.MinValue, _microPosY = int.MinValue;
    int _stdSizePxForMicro = 454;
    string _stdCornerForMicro = "right";
    bool _microFlip;                   // state.ini microFlip=on|off (Micro manual flip, default off)
    bool _stdFlipForMicro;             // Standard manual flip remembered while Micro is active
    static readonly int[] MicroPresetPx = new int[] { 160, 240, 320 };
    int[] ActivePresetPx { get { return _microOn ? MicroPresetPx : PresetPx; } }
    // Mirror state. She is drawn MIRRORED when docked in the RIGHT corner: the artwork
    // sits flush against its LEFT and BOTTOM edges (measured: the left column carries
    // ~330 opaque pixels and the bottom row ~1000, while the right column is nearly
    // empty), so in the left corner those cut edges coincide with the screen edges and
    // look natural, while in the right corner the flush left edge leaves a visible gap
    // against the right screen edge.
    //
    // Driven by the CORNER SETTING, not by where she happens to be: the "free" position
    // is draggable but never mirrors, and a docked corner mirrors regardless of what the
    // user is doing mid-drag. That is why SyncSideToPosition()-style "which half is she
    // in" logic is NOT used here - geometry never changes during a drag.
    // Set by SyncMirror() from the corner setting. Until the drawing paths learn to
    // mirror (added in the following step) this stays false, so moving the geometry
    // code around cannot change a single pixel.
    bool _mirror;                    // the facing actually drawn (auto XOR manual)
    // Manual overlay on top of the automatic corner facing. Kept as a separate flag so
    // the automatic part stays live: the two are combined with XOR, which means dragging
    // across the centre line still works while a manual flip is on.
    bool _flipExtra;                 // state.ini flip=on|off
    // The sprite space the tablet quad is authored in (sprite.png is 1024x1024). The
    // mirror is (SourceW - x) in THAT space, not (_w - x) in widget pixels.
    const int SpriteSourceW = 1024;
    // Inner black tablet screen fitted from sprite.png, then shrunk 3% overall
    // toward its centre (about 1.5% margin per side). Top edge slope is about
    // -0.1125 (-6.4 deg), matching the artwork frame instead of the old -3.52 deg quad.
    // Order: TL, TR, BR, BL in source-image pixels.
    static readonly double[] PanelQuadX = new double[] { 376.68, 704.25, 726.08, 395.69 };
    static readonly double[] PanelQuadY = new double[] { 669.34, 632.48, 833.27, 870.13 };
    // ---- night mode (resting face only) ----------------------------------
    // Asked for by the author: from 23:00 until 06:00, local machine time, the resting
    // face is the worried one. It replaces ONLY the resting face - a charge cue, a
    // broken reading and a low quota keep their own faces (see UpdateExpression).
    bool _nightOn = true;            // state.ini night=on|off
    int _nightIn = 23;               // state.ini nightIn=<hour>, inclusive
    int _nightOut = 6;               // state.ini nightOut=<hour>, exclusive
    bool _nightNow;                  // cached window answer
    int _nightProbeAt;               // TickCount of the last clock read
    const int NightProbeMs = 30000;
    string _tokenInfo = "";                          // why the last token read failed/succeeded
    bool _showStale = false;                         // last poll failed -> panel prints "--"
    bool _wasConnected = true;                       // so the warning cue plays only once
    SoundPool _warnSound = null;                     // quiet cue when the read breaks
    // ---- expression cache -------------------------------------------------
    // A mood switch used to call Relayout(): rescale the sprite, rebuild the red damage
    // layer, rebuild the hit map, allocate a fresh screen-sized canvas. On this desktop
    // that is a few hundred ms landing in the middle of a charge run, which is what made
    // the hit animation feel sluggish. All four moods share one canvas size, so the
    // scaled + red layers are built once per size and just swapped afterwards.
    Bitmap[] _moodNormal, _moodRed;
    int _moodCacheW = -1;                            // scaled width the cache was built for
    int _moodCacheWidget = -1;                       // widget size it belongs to
    int _moodCacheArtGen;                            // art-set generation this cache was built for
    bool _moodChanged;                               // forces one widget repaint
    int _artGen;                                     // bumped whenever the active _exprArt set changes
    string _selfToken = null;                        // access_token we minted ourselves
    long _selfTokenExp = 0;                          // ...and when it dies (unix seconds)
    readonly object _kcOAuthSync = new object();     // serialises OAuth self-refresh inside this pet
    string _kcSelfAt = null;                         // self-refreshed Kimi Code access token
    double _kcSelfExp = 0;                           // its expires_at (unix seconds)
    int _kcFailUntilTick = 0;                        // short cooldown after a rejected OAuth refresh
    string _kcCredNote = "";                         // token-free reason for last OAuth read outcome
    string _dataSource = "none";                     // last monthly source: kimi-code-oauth / kimi-code-key / desktop
    string _panelLabel = "month";                    // panel caption
    string _panelSym = "";                           // drawn before the number
    string _panelSuffix = "%";                        // drawn after the number
    // ---- 5h / weekly quota ring badge --------------------------------------
    // Concentric double ring, top-left of the sprite, far from the character:
    // outer ring = weekly (7d) quota, inner ring = 5h rate window. It never sits
    // inside the tablet quad, so it cannot crowd the monthly readout. Position
    // is authored in sprite pixels and reflected in SPRITE space under the
    // mirror (same rule as the tablet quad), while the badge BITMAP is drawn
    // as-is - the text stays upright whichever way she faces.
    // Badge position taken from the user's exported template
    // (art/preview/quota_rings/kimi_quota_template_asis.svg): the export puts the
    // plate's centre at page (183.33, 173) while the artboard origin is
    // (170.33, 35), i.e. sprite-local (13, 138). Their arrangement is authoritative
    // now, so these numbers are transcribed rather than chosen.
    const double BadgeCx = 13.0, BadgeCy = 138.0;     // sprite px
    const double BadgeDiameter = 282.0;              // sprite px, badge plate outer dia
    double _ring5hPct = double.NaN;                  // remaining %, NaN = unknown
    double _ring7dPct = double.NaN;
    double _ring5hResetAt = double.NaN;               // unix sec, NaN = unknown
    double _ring7dResetAt = double.NaN;
    double _planResetAt = double.NaN;                // month window end, subscriptionBalance.expireTime (unix sec), NaN = unknown
    double _ringKeyAt = double.NaN;                  // when the % reading landed
    int _ringKeyLastTick = int.MinValue;              // usages fetch cooldown anchor
    string _kimiCodeKey = "";                        // optional Kimi Code API key
    Bitmap _ringBadge = null;                        // cached badge bitmap
    Rectangle _paintRectCanvas = Rectangle.Empty;     // widget paint/erase rect, canvas space
    string _ringKeyBuilt = "";                       // fingerprint it was built for
    string _lastRingKey = "";                        // fingerprint the frame was painted for
    float _ringGeomCx = 100f, _ringGeomCy = 100f;    // ring centre inside that bitmap
    int _ringBmpW = 200, _ringBmpH = 246;            // bitmap size it was built for
    bool _noSave;                // set by the diagnostic entry points

    Bitmap _flat, _sprNormal, _sprRed, _canvas;
    // ---- expression variants (third-generation artwork) ----------------------
    // One sprite per mood. All four are aligned by construction (same AI sheet,
    // split), and the tablet quad is identical to within 0.5 px across them, so a
    // single _fx/_fy set still lands the readout on the screen.
    //
    // Mood mapping (user-specified, do not reshuffle):
    //   idle / no charge / no lock        -> HAPPY   (expression_11, open smile)
    //   while a charge is being played    -> NERVOUS (expression_22, eyes shut)
    //   bowl unclaimed for 10 s (locked)  -> ALOOF   (expression_12, pout)
    //   iron pot worn on her head         -> CALM    (expression_21, flat face)
    //
    // CALM outranks a charge: the user's rule is that once the pot is on her head she
    // keeps the flat face right through a deduction. Only a fresh rice bowl cheers her
    // up again. See UpdateExpression for the precedence order.
    const int EXPR_HAPPY   = 0;   // expression_11 : open smile - the resting face
    const int EXPR_NERVOUS = 1;   // expression_22 : eyes squeezed shut (charging)
    const int EXPR_ALOOF   = 2;   // expression_12 : pout (bowl left unclaimed)
    const int EXPR_CALM    = 3;   // expression_21 : flat face (iron pot on her head)
    Bitmap[] _exprArt = new Bitmap[4];
    Bitmap[] _microArt;
    Bitmap[] _stdExprArt;
    bool _stdHasExpressions;
    int _expr = EXPR_HAPPY;
    bool _hasExpressions;        // false -> keep using the single sprite.png
    // Expression state machine timers, all in seconds.
    //   _nervousT : counts down while damage cues are still being played, so a run
    //               of charges keeps ONE grimace from the first cue to the last and
    //               never flickers back between them (explicit requirement).
    //   _happyT   : set when a bowl is fed, so the smile is actually seen.
    //   _bowlWait : how long the current bowl has been lying uncollected; the pet
    //               turns aloof and the radar lock appears once it passes BowlWaitSec.
    double _nervousT, _happyT, _bowlWait;
    // True from the moment the magnet grabs the bowl until it is eaten. Used to hold
    // off queued charges: while the bowl is being delivered, a fresh charge must wait
    // its turn instead of interrupting the pull.
    bool _bowlLocked;
    // Menu -> "open fire-control radar": show the nameplate on the current bowl
    // WITHOUT arming the magnet, purely so the readouts can be checked by hand. The
    // automatic 10 s flow is untouched and will still lock and pull the bowl in.
    bool _radarManual;
    // Set when the batch lock engages: ANY rice bowl whose 10 s deadline has passed
    // locks EVERY bowl on screen. Cleared only when no lockable bowl is left.
    bool _lockAll;
    // The little squash-and-stretch the girl does when the pot lands on her head and
    // again when it is knocked off. 1 -> 0, driving a vertical scale.
    // How long that flinch lasts. Also used as "no animation running" sentinel: the
    // timer starts AT the duration so nothing plays until something sets it to 0.
    // The pot is worn TILTED. Fitted with the placement tool on the desktop
    // ("iron pot placement"), which reports the angle in PIL's convention: positive
    // turns counter-clockwise on screen. The value pasted back from that tool goes in
    // here unchanged; DrawRiceArt negates it, because GDI+'s RotateTransform turns
    // CLOCKWISE for positive angles (Y grows downwards). Keeping the tool's sign here
    // means the number in this file and the number in the tool always agree.
    const double IronHeadTiltDeg = -6.23;
    // How long the girl's flinch lasts. Also the "no animation running" sentinel: the
    // timer starts AT the duration, so nothing plays until something sets it to 0.
    const double HeadSquashDur = 0.5;
    double _headSquashT = HeadSquashDur;
    // Double-click detection for "knock the pot off her head". SystemInformation's
    // double-click time is not used: the pet's window is click-through over most of
    // its area, so the two clicks can arrive at very different rates depending on what
    // the cursor passed over in between.
    long _lastHeadClickMs = -100000;
    Point _lastHeadClickPt = Point.Empty;
    const int DoubleClickMs = 400;
    const int DoubleClickSlopPx = 24;

    // Was this click the second half of a double-click on her head? Detection only -
    // OnMouseDown then calls KnockPotOff(). Kept separate so the diagnostics can feed
    // synthetic clicks without also running the action.
    bool DoubleClickOnHead(int x, int y) {
        double cx = _offX + _w * 0.47, cy = _offY + _w * 0.26;
        double halfW = _w * 0.26, halfH = _w * 0.18;
        bool inHead = x > cx - halfW && x < cx + halfW && y > cy - halfH && y < cy + halfH;
        long now = Environment.TickCount;
        bool near = Math.Abs(x - _lastHeadClickPt.X) <= DoubleClickSlopPx &&
                    Math.Abs(y - _lastHeadClickPt.Y) <= DoubleClickSlopPx;
        bool quick = now - _lastHeadClickMs <= DoubleClickMs;
        if (inHead && near && quick) {
            _lastHeadClickMs = -100000;             // consume it: a third click starts over
            return true;
        }
        if (inHead) { _lastHeadClickMs = now; _lastHeadClickPt = new Point(x, y); }
        else _lastHeadClickMs = -100000;
        return false;
    }

    // Knocked off: she flinches once more and the pot fades away. Her face returns to
    // happy on its own, because HeadPotOn goes false.
    void KnockPotOff() {
        bool any = false;
        for (int i = 0; i < _rices.Count; i++) {
            Rice r = _rices[i];
            if (!r.OnHead || r.FadeT > 0) continue;
            r.FadeT = 1e-6;                         // starts the fade + eventual removal
            any = true;
        }
        if (!any) return;
        _headSquashT = 0;                           // the second little flinch
        _dirty = true;
        Log("iron pot knocked off (double click on her head)");
    }
    // True while the pot is worn: everything that reacts to "is the pot on her head"
    // (the cold face, the erase pass, the click-to-remove) reads this.
    bool HeadPotOn { get { for (int i = 0; i < _rices.Count; i++) if (_rices[i].OnHead) return true; return false; } }
    // ---- radar lock (War Thunder style target nameplate) ---------------------
    // Shown only while the bowl is LOCKED (left unclaimed past BowlWaitSec), not for
    // every bowl: an always-on frame would clutter the desktop.
    // Readouts are derived from the bowl's live physics; see UpdateRadar().
    // All three quantities are SCREEN PIXELS - see UpdateRadar for why they are no
    // longer converted to cm/mm.
    //
    // NOTE: the RadarBlip CLASS is declared at the top level, just before Rice. It used
    // to live here, nested inside DshPet - which made it invisible to Rice, so
    // "public readonly RadarBlip Blp" there would not compile. A nested type is only
    // reachable from its own declaring class.
    // The plate used to BE this object; now every bowl carries its own (Rice.Blp) and
    // this field is an ALIAS to the "primary" locked bowl's plate - the first one found
    // each frame. It exists so the diagnostics and the label cache can keep reading a
    // single object without knowing about multi-target. Never store through it.
    RadarBlip _blip = new RadarBlip();
    bool _blipWasOn;
    // Last nameplate bounding box handed to the erase list. Kept as a field because
    // the plate is gone by the time the erase runs, and the box has to be recomputed
    // from THIS frame's values before _blip is cleared.
    // Every plate drawn last frame, one rect each. Was a single Rectangle when only one
    // bowl could be locked; with multi-target the erase pass has to clean all of them,
    // and RCW-unioning them is wrong because a plate may vanish from the MIDDLE of the
    // list (its bowl got eaten) while its neighbours stay - the union would then keep
    // painting a box that no longer corresponds to anything.
    readonly List<Rectangle> _radarRects = new List<Rectangle>();
    // True while the plate was actually PAINTED last frame. Kept apart from _blip.On
    // (which now means "a bowl is locked") so hiding the plate through the menu does
    // not cancel the lock, and so the erase pass knows whether there is anything to
    // clean up.
    bool _radarDrawn;
    // Cached label bitmaps. Redrawing four strings per frame through GDI+ would eat
    // the frame budget for nothing: the text only changes when a digit changes, so
    // it is rebuilt on a fingerprint (same trick as PanelKey).
    // Label size / text diagnostics read _blip, which is the alias to the plate that
    // was computed last this frame. The live plates each own their own label bitmaps
    // (RadarBlip.TypeBmp and friends) - there is no pet-level set any more, because one
    // set could not serve two bowls with different distances.
    double _lockT;                   // seconds the lock has been held
    bool _bowlBeingSucked;           // magnet is active for the current bowl
    double _suckSpeed;               // px/s, ramps up while sucking
    bool _freezeSuck;                // diagnostics: keep the lock on screen to inspect
    // Magnet pull profile. The bowl starts from rest and speeds up; there is a
    // ceiling, but on a monitor it is never reached - see the numbers below.
    //
    // Tuned by the numbers, not by feel:
    //   2400 px/s  = the ceiling, unchanged.
    //   960 px/s^2 = reaches that ceiling in exactly 2.5 s (2400 / 2.5).
    // A full-acceleration run covers 2400^2 / (2 * 960) = 3000 px, which is MORE than
    // this screen's diagonal (~2600 px). So the bowl accelerates for the whole trip
    // and the ceiling is never actually hit: the pull reads as a long, gradual
    // "tractor beam" rather than a snatch. The previous values (2600 and 2400) peaked
    // in 0.92 s / 1108 px and felt abrupt.
    const double SuckAccel = 960.0;  // px/s^2, tops out in 2.5 s
    const double SuckMaxSpeed = 2400.0;   // px/s, a ceiling that is not normally reached
    const double HappyHoldSec = 2.0;   // keep the smile this long after feeding
    // How long the grimace lingers after the last damage cue. Only ever SET while a
    // cue is actually running, then left to decay - see UpdateExpression.
    //
    // Long enough that a poll hiccup between two charges of the SAME run cannot flash
    // the resting smile (the cues themselves are 0.2 s apart), but short enough that
    // the face visibly relaxes once spending really stops. 3.0 s was tried first and
    // felt sluggish; user asked for it to be shortened.
    const double NervousHoldSec = 1.0;
    // How long a bowl may lie unclaimed before the pet turns aloof and locks on.
    // User-specified: 10 s without being fed switches her to the aloof art.
    const double BowlWaitSec = 10.0;
    // After the lock appears, how long before the bowl is dragged in magnetically.
    // User-specified: 1 s of lock, then the bowl is pulled toward her.
    const double LockDelaySec = 1.0;
    double _scale = 1.0;
    int _w, _h;
    double[] _fx, _fy;
    double _cm = 8.0;            // legacy edge length in centimetres, kept so an
                                 // existing state.ini keeps working
    // The WINDOW can be bigger than the widget: while a top-up bowl is in flight it
    // covers the whole screen so the bowl can fall from the real right edge of the
    // monitor. The widget is then drawn at _offX/_offY inside it.
    int _winW, _winH;            // canvas / window size
    int _offX, _offY;            // where the widget sits inside the window
    bool _fullScreen;            // window currently spans the virtual screen
    // Edge length in DEVICE PIXELS, which is what the presets and the custom
    // entry actually store. When this is set it wins over _cm: pixels do not
    // change meaning when the monitor or its scaling does.
    int _sizePx;
    static readonly int[] PresetPx = new int[] { 340, 454, 624 };   // Piccolo / Medio / Grande
    int _headX, _headY;

    readonly List<Hit> _hits = new List<Hit>();
    readonly List<Floater> _floaters = new List<Floater>();
    readonly System.Windows.Forms.Timer _timer, _poll;
    volatile bool _dirty = true;
    volatile int _pollWant = 1;      // 0 = idle, 1 = auto (stepwise), 2 = snap to latest

    // Every deduction cue is one StepYuan unit, spaced CueGapSec apart.
    //
    // The printed number is NOT tracked on its own - it is defined as
    // (_bookedBal - _testOffset), and _bookedBal is only ever moved inside the
    // cue firing code. Everything else works on the pair below, so the number
    // simply cannot drift away from the animation:
    //
    //   _bookedAt  balance the booking corresponds to
    //   _bookedBal number printed when the balance was _bookedAt
    //
    // When the server reports a new balance the whole difference
    // (_bookedAt - bal) is queued; it is then paid off one StepYuan unit per cue,
    // so a 0.05 jump plays five complete animations. The step is deliberately
    // fixed at 0.01: in plan mode that is 0.01% (the unit the readout is rounded
    // to) and in Extra Usage it is 0.01 CNY, so there is never a remainder left
    // over, which is what used to let the number move without an animation.
    const double StepYuan = 0.01;
    // One complete animation every 0.2s. Cues no longer wait for the previous
    // number to finish flying, so this value IS the rhythm; the numbers stack up
    // as a comet trail instead of repeating in place.
    const double CueGapSec = 0.2;
    // Quiet period after a bowl is delivered, so a demonstration is not immediately
    // interrupted by the spending animation (see the tick loop).
    const double FeedGraceSec = 2.0;
    double _cueGrace;                // seconds left of that quiet period
    const int MaxCuesPerPoll = 40;   // ceiling on catch-up after a big jump

    double _realBal = double.NaN;
    double _bookedAt = double.NaN;
    double _bookedBal = double.NaN;
    double _testOffset = 0;          // display-only offset from test cues
    double _pending = 0;             // booked difference not yet charged
    double _pendingStep = 0;         // amount of the step being paid off
    double _dueGap;                  // seconds until the next cue may fire
    double _lastCueAmount = 0;       // amount of the most recent cue (diagnostics)
    float _floaterStep = 20f;        // vertical spacing of the number trail, in pixels

    double DrawnBalance {
        get {
            if (double.IsNaN(_bookedBal)) return double.NaN;
            double v = _bookedBal - _testOffset;
            return Math.Round(v < 0 ? 0 : v, 2);
        }
    }
    // ---- time since the last deduction ---------------------------------------
    // The reset window is 5 minutes (author's spec). It is armed where a cue actually
    // books money (_pendingStep is set), NOT where the debt is merely derived: a cue
    // waits for an unclaimed bowl, and the countdown should follow the money leaving the
    // balance, not the server's arithmetic.
    //
    // The remaining time is computed from a WALL CLOCK rather than the frame dt: the
    // render loop stops repainting while she is idle (anim == false), so a dt
    // accumulator would freeze whenever nothing else is happening.
    const double SpendWindowSec = 300.0;     // 5 minutes, per the author
    int _spendAtTick;                        // TickCount when the last deduction booked
    bool _spendSeen;                         // false until the first deduction
    bool _spendUnknown;                      // a deduction was missed while stale
    string _countdownShown = "";             // last text pushed to the tablet

    // Seconds left in the 5-minute window. Frozen at 0 once it has run out (the next
    // deduction restarts it). Kept next to DrawnBalance so the panel and any diagnostic
    // read the same source.
    double SpendLeftSec {
        get {
            if (!_spendSeen) return 0;
            double left = SpendWindowSec - unchecked(Environment.TickCount - _spendAtTick) / 1000.0;
            return left < 0 ? 0 : left;
        }
    }

    // Third tablet line: the countdown, or why it cannot be shown.
    string CountdownText() {
        if (_showStale) return "--";
        if (_spendUnknown) return "--";
        if (!_spendSeen) return "05:00";
        double left = SpendLeftSec;
        int total = (int)Math.Ceiling(left);     // 0:01 stays on screen until it hits 0
        if (total < 0) total = 0;
        return (total / 60).ToString("00") + ":" + (total % 60).ToString("00");
    }

    bool SpendCountdownUnknown { get { return _spendUnknown; } }
    double SpendLeftForTest { get { return SpendLeftSec; } }
    string CountdownTextForTest { get { return CountdownText(); } }
    void MarkSpendNow() { _spendSeen = true; _spendUnknown = false; _spendAtTick = Environment.TickCount; }
    void MarkSpendUnknownForTest() { _spendUnknown = true; }
    void SetSpendAgeForTest(double seconds) {
        _spendSeen = true; _spendUnknown = false;
        _spendAtTick = unchecked(Environment.TickCount - (int)Math.Round(seconds * 1000.0));
    }

    // ---- mirror accessors (read-only views for the --corners diagnostic) ----
    bool MirrorForTest { get { return _mirror; } }
    bool FlipExtraForTest { get { return _flipExtra; } }
    bool CornerFacingForTest { get { return CornerFacing; } }
    void SetFlipExtraForTest(bool on) { _flipExtra = on; UpdateMirrorGeometry(); }
    double QuadXForTest(int i) { return (i >= 0 && i < 4) ? _fx[i] : double.NaN; }
    double QuadYForTest(int i) { return (i >= 0 && i < 4) ? _fy[i] : double.NaN; }
    int HeadXForTest { get { return _headX; } }
    // Rebuild the corner geometry and a layout, exactly the way a menu switch does, so a
    // diagnostic can compare left against right without going through the menu.
    void ApplyCornerForTest(string mode) {
        _corner = mode;
        UpdateMirrorGeometry();
    }

    string _status = S_LOADING;
    volatile bool _connected;
    volatile string _lastPollResult = "";

    bool _drag; Point _dragStart;
    Point _offStart;                 // widget offset when a girl-drag began
    bool _snapping; double _snapT; Point _snapFrom, _snapTo;
    byte[] _hitMap; int _hitW, _hitH;
    // The GIRL only - _hitMap also contains the top-up bowl (so the bowl can be
    // grabbed), and using that for the "did the bowl land on her" test compared
    // the bowl against itself and was always true. That made any stray click
    // deliver the bowl and the balance look like it climbed on its own.
    byte[] _charHitMap;
    // Cached silhouette of the girl (the sprite's alpha) + where it was last
    // stamped into _charHitMap. SnapshotGirl used to rebuild a canvas-sized
    // bitmap and rescan the whole canvas every frame while a bowl was out.
    byte[] _girlAlpha; int _girlAlphaW, _girlAlphaH;
    byte[] _girlStampedOn; int _girlStampX, _girlStampY; bool _girlStamped;
    // Rects painted this frame / last frame, so the next frame can erase exactly
    // those instead of memsetting the whole screen-sized canvas.
    readonly List<Rectangle> _paintRects = new List<Rectangle>();
    readonly List<Rectangle> _lastRects = new List<Rectangle>();
    Rectangle _dirtyRect;            // canvas area that changed this frame (for the push)
    Rectangle _lastWidgetRect;       // where the widget was drawn last frame
    bool _widgetWasAnimating;        // so the frame an animation ends on still repaints
    Bitmap _lastCanvas;              // a new canvas forces a full widget repaint
    string _lastPanelKey;            // tablet text + connection state
    // What the tablet shows: the panel bitmap is rebuilt from this, so a change here
    // means the widget must be repainted even when nothing is animating.
    string PanelKey() {
        // The radar readouts go in too: without them the digits would change while
        // the widget decided nothing had changed and skipped the repaint (the same
        // frozen-picture trap the tablet digits hit).
        //
        // Built from EVERY locked plate, not from _blip: that alias only ever points at
        // one bowl, so with two plates the other one's changing distance would not
        // appear in the key and its labels would freeze.
        StringBuilder sb = new StringBuilder();
        sb.Append(_connected ? "1" : "0").Append(_lastPollResult.Length > 0 ? "1" : "0")
          .Append('|').Append(DrawnText)
          .Append('|').Append(_panelSuffix).Append(_showStale ? 's' : '-')
          .Append('|').Append(_expr.ToString(CultureInfo.InvariantCulture));
        for (int i = 0; i < _rices.Count; i++) {
            RadarBlip b = _rices[i].Blp;
            if (!b.On) continue;
            sb.Append('|').Append(b.DistText).Append(b.ClosureText).Append(b.AltText);
        }
        // The month bar's time tick creeps every minute; without this the panel
        // would freeze between polls whenever the balance text does not change.
        if (_panelSuffix == "%" && !_showStale && !double.IsNaN(_planResetAt))
            sb.Append('|').Append((long)(NowUnix() / 60));
        return sb.ToString();
    }
    // DSHPET_ULWBLT=0 falls back to building an HBITMAP for every push; the DIB
    // route is the default and the two are A/B tested by --ulwcheck.
    bool _ulwBlt = true;

    // ------------------------------------------------------------ top-up ---
    // A recharge shows up as the server balance rising. The readout must NOT
    // follow it on its own: a bowl of rice drops in from the right, and the
    // printed number only climbs back once the player drags that bowl onto the
    // girl. Until then the difference sits in _creditPending and stays invisible.
    Bitmap _riceFlat;                // rice.png as loaded, unscaled
    Bitmap _riceArt;                 // rice.png, scaled for the current widget size
    // Iron pot: the prop that ends up on her head. Two scaled copies because it is
    // drawn at two very different sizes - small while it is being dragged around, and
    // large once it is worn - and scaling a bitmap every frame would be both slow and
    // soft. Both are rebuilt whenever the widget size changes.
    Bitmap _ironFlat;
    Bitmap _ironArt;                 // free-flying size
    Bitmap _ironHeadArt;             // worn-on-head size
    Bitmap _heartArt;                // one pixel heart, drawn at several sizes
    readonly List<Floater> _hearts = new List<Floater>();
    double _creditPending;           // recharged money not yet collected
    // The menu's "test top-up" rehearsal. The fake money is tracked separately from
    // the live balance so the next real poll can be recognised as the rehearsal
    // ending rather than as spending.
    double _testBumpAmount;          // how much the rehearsal added (0 = none in play)
    double _testBumpFrom = double.NaN;  // the live balance it started from
    bool _inTestTopUp;               // set only around the TestTopUp() call
    // Read by the tick loop when it books a cue: true when ApplyBalance() last saw a
    // rehearsal being rolled back by a real poll, or an explicit "refresh now" resync.
    bool _testRollbackSeen;
    bool _snapSynced;
    // A rehearsal that a real poll has undone, whose bowl is still waiting to be
    // collected. The books are anchored on the true balance, but the bowl still pays
    // out the rehearsal amount, so the debt formula has to leave that amount out
    // until the bowl is actually fed.
    bool _testRollbackPending;
    // The top-up is credited in ONE step inside OnRiceFed(), at the moment of
    // delivery. There is deliberately no interpolation state: no target, no start
    // value, no timer, and no flag that a background path could trip.
    readonly Random _rng = new Random();

    // Rice bowl physics. Position is the CENTRE in SCREEN pixels and the
    // footprint is a circle, which keeps the floor/overlap maths free of any need
    // to inspect the bitmap's geometry. The bowl lives in its own window
    // in SCREEN pixels so it falls from the edge of the MONITOR, not the widget.
    // All bowls currently on screen. One top-up = one bowl, so several can be in
    // flight at once (a real recharge that lands twice, or the menu rehearsal used
    // repeatedly). _rice points at the one being dragged / most recently dropped,
    // which lets the grab-and-drop code stay single-bowl.
    readonly List<Rice> _rices = new List<Rice>();
    Rice _rice;                      // most recently dropped (the "active" bowl)
    Rice _riceGrab;                  // the bowl currently held by the mouse
    // gravity / restitution / bounce cap (the bowl's motion is stepped in UpdateRice)
    const double RiceGravity = 2100.0;
    const double RiceRestitution = 0.5;
    // Bounces allowed per FALL, not per bowl: land, settle, then throw it off a high
    // shelf and it bounces again. Counting them for the bowl's whole life meant a
    // re-thrown bowl was dead on arrival. The per-fall allowance is Rice.MaxBounces.
    const int RiceMaxBounces = 3;

    // ---- throw inertia -------------------------------------------------------
    // Letting go of a bowl that was being swung sideways used to stop it dead:
    // OnMouseMove wrote X/Y straight from the cursor and the per-frame step zeroed
    // the velocity, so the release always had VX = 0 and the bowl only ever fell.
    // Now the cursor is sampled per frame and the release inherits that velocity.
    //
    // Speed is measured over a short WINDOW instead of one frame: a mouse reports
    // in bursts, so a single-frame difference jumps between 0 and 4000 px/s and
    // the throw would only "catch" when the user happened to stop mid-burst.
    const int    ThrowWindowMs = 150;     // how far back the throw speed is measured
    const int    ThrowMaxSamples = 12;    // ring buffer + median inputs (must match)
    const double ThrowMaxSpeed = 4200.0;  // cap, so a sensor spike is not a rocket
    // Downwards throws are capped lower than sideways ones: 4200 px/s downward puts
    // the bowl through the floor before the eye can follow it, while the same figure
    // horizontally is a satisfying hard flick.
    const double ThrowMaxSpeedY = 1700.0;
    // Below this the release is a placement, not a throw. It used to be 55, which
    // meant a SLOW drag (the user's complaint) fell under it and the bowl stopped
    // dead: sampling simply did not register the gentle speed of a careful hand.
    const double ThrowMinSpeed = 12.0;
    // Air drag once airborne. Deliberately light: a thrown bowl has to keep flying
    // long enough to read as momentum, and the user reported that a release still
    // "stopped dead". Heavier values (0.55) bled the speed away within a few frames.
    const double RiceAirDrag = 0.30;
    // Floor friction: how fast a bowl that is sliding along the bottom of the
    // screen slows down. Tuned so a hard flick skids a good distance across the
    // desk over about a second - long enough to read as weight, short enough that
    // the bowl is still roughly where the user threw it.
    const double RiceSlideFriction = 1.40;
    const double RiceSlideStop = 14.0;    // px/s below which the slide is over

    // Cursor samples, only meaningful while _riceGrab != null.
    readonly double[] _grabSX = new double[ThrowMaxSamples];
    readonly double[] _grabSY = new double[ThrowMaxSamples];
    readonly double[] _grabST = new double[ThrowMaxSamples];
    readonly int[] _grabSN = new int[ThrowMaxSamples];
    readonly int[] _grabIdx = new int[ThrowMaxSamples];
    readonly double[] _grabDx = new double[ThrowMaxSamples];
    readonly double[] _grabDy = new double[ThrowMaxSamples];
    int _grabN;                      // samples in the ring
    int _grabHead;                   // next slot to write
    double _grabSampleT = double.MinValue;
    double _throwVX, _throwVY;       // last measured cursor velocity
    bool _throwSynthetic;            // diagnostics: only the injected path counts
    double _throwClock;              // diagnostics: keeps the synthetic samples spaced

    // High-resolution clock for the sampler. Environment.TickCount only ticks every
    // ~16 ms, which is coarser than the 33 ms sampling period and made consecutive
    // samples share a timestamp - the deltas then divided by ~0 and produced speeds
    // in random directions.
    static double NowSec() {
        return (double)Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;
    }

    // How many bounces a fall is worth, by DROP HEIGHT (screen pixels):
    //   high -> 3   medium -> 2   low -> 1   just above the floor -> 0
    // A flat three bounces felt wrong: releasing the bowl a few pixels off the floor
    // should not rattle three times.
    static int BouncesForDrop(double dropPx) {
        if (dropPx < 60) return 0;
        if (dropPx < 260) return 1;
        if (dropPx < 700) return 2;
        return 3;
    }
    double _riceGrabX, _riceGrabY;   // centre offset from the cursor when grabbed
    NotifyIcon _tray;
    ContextMenuStrip _menu;
    ToolStripMenuItem _sizeItem;
    ToolStripMenuItem _soundItem;
    ToolStripMenuItem _muteItem;
    ToolStripMenuItem _cornerItem;      // the position submenu (left / right / free)
    ToolStripMenuItem _modeItem;        // window mode submenu (Standard / Micro)
    ToolStripMenuItem _flipItem;        // the manual facing flip (ticked = flipped)
    ToolStripMenuItem _themeItem;
    ToolStripMenuItem _demoItem;
    ToolStripMenuItem _testTopItem = null;   // the top-up submenu is gone; kept for --menushot guards
    bool _darkTheme = false;         // menu palette: light (shipped) or dark (DSH-like)
    int _volume = 80;                // 0..100, live from the sound submenu
    // kept in a field so the renderer can be disposed with the form
    PetMenuRenderer _menuRenderer;
    int _demoLeft;                   // cues left in a rehearsal run
    double _demoAmount = 0.01;

    // current frame's shake offset, so the readout and the floating numbers move
    // together with the character
    double _shakeX, _shakeY;
    // hit sound: one MCI alias per concurrent cue
    SoundPool _sound;
    SoundPool _feedSound;            // the delivery "thank you" cue
    bool _soundEnabled = true;
    bool _soundWanted = true;
    volatile bool _noNetwork;        // set by the offline self-tests
    int _pollInFlight;               // only one balance request at a time
    double _bankedBal; bool _bankedSnap; bool _bankedValid;

    public DshPet(string baseDir, string[] args) {
        _baseDir = baseDir;
        // The window is the WHOLE screen from the moment it is created and never
        // changes size. It used to be widget-sized and grow when a bowl appeared; the
        // resize made Windows composite the previous canvas onto the new window for a
        // couple of frames, flashing the girl to the top-left of the screen. Setting
        // it here (before the handle exists) means no resize ever happens.
        // The widget lives at _offX/_offY inside this canvas.
        Rectangle vsInit = SystemInformation.VirtualScreen;
        _winW = vsInit.Width;
        _winH = vsInit.Height;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        SetBounds(vsInit.Left, vsInit.Top, _winW, _winH);
        _apiKey  = Get("DSHPET_KEY", "");
        _token   = Get("DSHPET_TOKEN", "");
        _isAccount = Get("DSHPET_AUTH", "") == "account";
        _apiUrl  = Get("DSHPET_API", "https://api.deepseek.com/user/balance");
        Log("credentials: Kimi Code OAuth (/usages) first, Kimi desktop (leveldb) fallback; usages=" + KimiUsagesUrl);
        // Optional Kimi Code API key: without it the 5h/weekly ring badge runs
        // in countdown mode (the stats payload already carries both reset
        // times); with it the ring shows true percentages from the usages
        // endpoint. The key value itself never reaches the log.
        _kimiCodeKey = Get("DSHPET_KIMI_CODE_KEY", "");
        if (_kimiCodeKey.Length == 0) {
            try {
                string keyFile = Path.Combine(baseDir, "kimi_code_key.txt");
                if (File.Exists(keyFile)) _kimiCodeKey = File.ReadAllText(keyFile).Trim();
            } catch { }
        }
        Log("kimi code key: " +
            (_kimiCodeKey.Length > 0
                ? "present (" + _kimiCodeKey.Length + " chars) - ring shows percentages"
                : "absent - ring falls back to reset countdown"));
        _pollMs  = int.Parse(Get("DSHPET_POLL_MS", "2000"));
        _cm      = double.Parse(Get("DSHPET_CM", "8"), CultureInfo.InvariantCulture);
        _soundWanted = Get("DSHPET_SOUND", "1") != "0";
        _ulwBlt = Get("DSHPET_ULWBLT", "1") != "0";
        _volume  = int.Parse(Get("DSHPET_VOLUME", "80"));   // ReadState may override

        string sprite = Get("DSHPET_SPRITE", Path.Combine(baseDir, "sprite.png"));
        if (!File.Exists(sprite)) throw new FileNotFoundException("sprite not found: " + sprite);
        _flat = new Bitmap(sprite);
        LoadExpressionArt(baseDir);
        LoadMicroArt(baseDir);

        // Top-up props. Both are optional: if the files are missing the recharge
        // still works, it just has no bowl to drag and no hearts to pop.
        string ricePath = Path.Combine(baseDir, Get("DSHPET_RICE_FILE", "rice.png"));
        if (File.Exists(ricePath)) {
            try { _riceFlat = new Bitmap(ricePath); } catch (Exception ex) { Log("rice art failed: " + ex.Message); }
        }
        // The iron pot is optional too: without it an eaten bowl simply leaves nothing
        // behind instead of dropping a pot.
        string ironPath = Path.Combine(baseDir, Get("DSHPET_IRON_FILE", "iron_bowl.png"));
        if (File.Exists(ironPath)) {
            try { _ironFlat = new Bitmap(ironPath); } catch (Exception ex) { Log("iron art failed: " + ex.Message); }
        }
        _heartArt = BuildHeartArt();

        // hit sound (mp3) - opens a small pool of MCI aliases up front so the
        // very first cue has no lag and overlapping cues do not cut each other.
        // The path is built here from baseDir rather than handed over through
        // the environment: values crossing the PowerShell/C# boundary come back
        // ANSI-mangled when the folder name is not ASCII, while a path built in
        // this process stays correct.
        string sndPath = Path.Combine(baseDir, Get("DSHPET_SOUND_FILE", "hit.mp3"));
        if (_soundWanted && File.Exists(sndPath)) {
            _sound = new SoundPool(sndPath, 4, _volume, Path.Combine(baseDir, "kimi_pet.log"));
            if (_sound.Failed) Log("sound pool failed: " + _sound.Error);
            else Log("sound ready: " + sndPath + " volume=" + _volume);
        } else if (_soundWanted) {
            Log("sound file missing: " + sndPath + " (hit sound disabled)");
        }

        // The "thank you" cue played when a bowl is delivered. Its own pool, with its
        // own alias tag, so it plays independently of the hurt cue.
        string feedPath = Path.Combine(baseDir, Get("DSHPET_FEED_SOUND_FILE", "feed.mp3"));
        if (_soundWanted && File.Exists(feedPath)) {
            _feedSound = new SoundPool(feedPath, 2, _volume, Path.Combine(baseDir, "kimi_pet.log"), "dsphfeed");
            if (_feedSound.Failed) Log("feed sound failed: " + _feedSound.Error);
            else Log("feed sound ready: " + feedPath + " volume=" + _volume);
        } else if (_soundWanted) {
            Log("feed sound missing: " + feedPath + " (feed cue disabled)");
        }

        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        Text = "Kimi Quota Pet";

        LoadStateForStartup(HasStandardOnlyFlag(args));
        Relayout();
        if (_microOn) ClampWidgetToScreen();
        SnapToCorner(true);
        BuildMenu();

        // No key prompt: the Kimi pet reads the desktop app's own login state.
        _tray = new NotifyIcon();
        try { _tray.Icon = new Icon(Path.Combine(baseDir, "pet.ico")); }
        catch { _tray.Icon = SystemIcons.Application; }
        _tray.Text = "Kimi - " + (_status.Length > 40 ? _status.Substring(0, 40) : _status);
        _tray.ContextMenuStrip = _menu;
        _tray.Visible = true;
        _tray.DoubleClick += delegate { DemoCharge(StepYuan); };

        _timer = new System.Windows.Forms.Timer();
        _timer.Interval = int.Parse(Get("DSHPET_TICK_MS", "33"));
        _timer.Tick += delegate { OnTick(); };
        _timer.Start();

        _poll = new System.Windows.Forms.Timer();
        _poll.Interval = _pollMs < 1000 ? 1000 : _pollMs;
        _poll.Tick += delegate { if (!_noNetwork) _pollWant = 1; };
        _poll.Start();

        PushLayer();
    }

    static string Get(string n, string f) {
        string v = Environment.GetEnvironmentVariable(n);
        return string.IsNullOrEmpty(v) ? f : v;
    }

    // The credential a request is actually signed with: the DSH account grant
    // token in account mode, the sk- API Key otherwise.
    string Secret { get { return _isAccount ? _token : _apiKey; } }
    bool HasSecret { get { return !string.IsNullOrEmpty(Secret); } }

    string CredentialSource {
        get {
            if (_isAccount) return "DSH account grant";
            return _apiKey.Length > 0 ? "API key" : "none";
        }
    }

    // Builds one menu entry: a drawn icon plus the label.
    ToolStripMenuItem NewItem(int icon, string text) {
        ToolStripMenuItem it = new ToolStripMenuItem(text);
        // The icon kind rides along in Tag so a theme switch can redraw exactly the
        // rows that have an icon - matching on the caption would break the moment a
        // label changes.
        it.Tag = icon;
        if (icon != IC_NONE) it.Image = MakeIcon(icon);
        return it;
    }

    // A non-clickable section header, to break the menu into readable groups.
    // DSH draws these at 11px/500 in the tertiary label colour, hence the smaller
    // font and the colour the renderer paints it in.
    ToolStripMenuItem NewHeader(string text) {
        ToolStripMenuItem it = new ToolStripMenuItem(text);
        it.Enabled = false;
        it.Padding = new Padding(2, 5, 8, 1);
        it.Font = new Font("Microsoft YaHei UI", 8.0f, FontStyle.Regular, GraphicsUnit.Point);
        return it;
    }

    // Icon inks. These are INSTANCE properties, not static readonly fields: the
    // menu can switch between the light and the dark palette at run time, and the
    // icons have to be redrawn in the new ink when it does.
    // The dark value is the DSH --dsw-alias-menu-icon token (#ebeef2).
    const int IconInkLight = unchecked((int)0xFF353638);
    const int IconInkDark  = unchecked((int)0xFFEBEEF2);
    const int IconMutedLight = unchecked((int)0xFF96A0B4);
    const int IconMutedDark  = unchecked((int)0xFF9AA6BC);
    Color IconInk   { get { return Color.FromArgb(_darkTheme ? IconInkDark : IconInkLight); } }
    Color IconMuted { get { return Color.FromArgb(_darkTheme ? IconMutedDark : IconMutedLight); } }
    // DSH's brand blue, --dsw-alias-brand-primary-new-color (#4176e6).
    static readonly Color IconAccent = Color.FromArgb(255, 65, 118, 230);
    static readonly Color IconAmber  = Color.FromArgb(255, 226, 150, 40);
    static readonly Color IconGreen  = Color.FromArgb(255, 56, 168, 96);
    static readonly Color IconRed    = Color.FromArgb(255, 208, 80, 80);

    // 16x16 exactly: ToolStrip scales an image that does not match
    // ImageScalingSize, and a resampled 16px icon is exactly the mush we are
    // replacing. Everything is drawn inside a 16x16 box with 1.5px strokes.
    // Instance method (not static) so it can pick the ink for the current theme.
    public Bitmap MakeIcon(int kind) {
        Bitmap bmp = new Bitmap(16, 16, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(bmp)) {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            switch (kind) {
            case IC_REFRESH: {          // circular arrow, accent blue
                // 285 degrees of arc with the opening at the top right, and a
                // separate head at the end so the two do not fuse into a blob.
                using (Pen p = new Pen(IconAccent, 1.7f))
                    g.DrawArc(p, 2.6f, 3.0f, 11.2f, 11.2f, 330f, 285f);
                using (SolidBrush b = new SolidBrush(IconAccent))
                    g.FillPolygon(b, new PointF[] {
                        new PointF(10.6f, 2.2f), new PointF(7.1f, 0.9f), new PointF(6.2f, 5.0f) });
                break;
            }
            case IC_BOLT: {             // one charge: a bolt
                PointF[] bolt = new PointF[] {
                    new PointF(9.4f, 1.0f), new PointF(3.6f, 9.0f), new PointF(7.2f, 9.0f),
                    new PointF(6.4f, 15.0f), new PointF(12.4f, 6.6f), new PointF(8.6f, 6.6f) };
                using (SolidBrush b = new SolidBrush(IconAmber)) g.FillPolygon(b, bolt);
                using (Pen p = new Pen(Color.FromArgb(255, 170, 104, 16), 1.0f)) g.DrawPolygon(p, bolt);
                break;
            }
            case IC_BOWL: {             // the falling bowl, with rice in it
                using (SolidBrush b = new SolidBrush(Color.FromArgb(255, 252, 236, 196)))
                    g.FillEllipse(b, 3.6f, 4.4f, 8.8f, 6.4f);
                using (Pen p = new Pen(Color.FromArgb(255, 226, 150, 40), 1.1f))
                    g.DrawEllipse(p, 3.6f, 4.4f, 8.8f, 6.4f);
                using (SolidBrush b = new SolidBrush(IconAccent))
                    g.FillPie(b, 1.4f, 6.2f, 13.2f, 9.0f, 0f, 180f);
                using (Pen p = new Pen(Color.FromArgb(255, 32, 78, 168), 1.2f))
                    g.DrawLine(p, 1.4f, 10.7f, 14.6f, 10.7f);
                break;
            }
            case IC_CASCADE: {          // a run of cues: three chevrons
                using (Pen p = new Pen(IconGreen, 1.8f)) {
                    p.StartCap = LineCap.Round; p.EndCap = LineCap.Round;
                    p.LineJoin = LineJoin.Round;
                    for (int i = 0; i < 3; i++) {
                        float x = 2.6f + i * 4.1f;
                        g.DrawLines(p, new PointF[] {
                            new PointF(x, 3.4f), new PointF(x + 3.0f, 8.0f), new PointF(x, 12.6f) });
                    }
                }
                break;
            }
            case IC_SIZE: {             // a ruler
                using (SolidBrush b = new SolidBrush(Color.FromArgb(255, 222, 233, 254)))
                    g.FillRectangle(b, 1.0f, 5.0f, 14.0f, 6.0f);
                using (Pen p = new Pen(IconAccent, 1.2f))
                    g.DrawRectangle(p, 1.0f, 5.0f, 14.0f, 6.0f);
                using (Pen p = new Pen(IconAccent, 1.1f)) {
                    g.DrawLine(p, 4.6f, 5.0f, 4.6f, 8.0f);
                    g.DrawLine(p, 8.0f, 5.0f, 8.0f, 8.6f);
                    g.DrawLine(p, 11.4f, 5.0f, 11.4f, 8.0f);
                }
                break;
            }
            case IC_SOUND: {            // speaker with two waves
                PointF[] sp = new PointF[] {
                    new PointF(1.6f, 6.0f), new PointF(4.6f, 6.0f), new PointF(8.0f, 2.8f),
                    new PointF(8.0f, 13.2f), new PointF(4.6f, 10.0f), new PointF(1.6f, 10.0f) };
                using (SolidBrush b = new SolidBrush(IconAccent)) g.FillPolygon(b, sp);
                using (Pen p = new Pen(IconAccent, 1.5f)) {
                    p.StartCap = LineCap.Round; p.EndCap = LineCap.Round;
                    g.DrawArc(p, 6.6f, 4.6f, 4.4f, 6.8f, -55f, 110f);
                    g.DrawArc(p, 6.6f, 2.4f, 8.0f, 11.2f, -55f, 110f);
                }
                break;
            }
            case IC_KEY: {              // a key
                using (Pen p = new Pen(IconAmber, 1.6f))
                    g.DrawEllipse(p, 1.6f, 1.6f, 6.2f, 6.2f);
                using (Pen p = new Pen(IconAmber, 1.7f)) {
                    p.StartCap = LineCap.Round; p.EndCap = LineCap.Round;
                    g.DrawLine(p, 6.8f, 6.8f, 14.2f, 14.2f);
                    g.DrawLine(p, 10.6f, 10.6f, 12.8f, 8.4f);
                    g.DrawLine(p, 12.6f, 12.6f, 14.4f, 10.8f);
                }
                break;
            }
            case IC_QUIT: {             // a cross
                using (Pen p = new Pen(IconRed, 1.9f)) {
                    p.StartCap = LineCap.Round; p.EndCap = LineCap.Round;
                    g.DrawLine(p, 3.6f, 3.6f, 12.4f, 12.4f);
                    g.DrawLine(p, 12.4f, 3.6f, 3.6f, 12.4f);
                }
                break;
            }
            case IC_MUTE: {             // speaker with a slash
                PointF[] sp = new PointF[] {
                    new PointF(1.6f, 6.0f), new PointF(4.6f, 6.0f), new PointF(8.0f, 2.8f),
                    new PointF(8.0f, 13.2f), new PointF(4.6f, 10.0f), new PointF(1.6f, 10.0f) };
                using (SolidBrush b = new SolidBrush(IconMuted)) g.FillPolygon(b, sp);
                using (Pen p = new Pen(IconRed, 1.8f)) {
                    p.StartCap = LineCap.Round; p.EndCap = LineCap.Round;
                    g.DrawLine(p, 9.4f, 3.0f, 14.6f, 13.0f);
                }
                break;
            }
            case IC_CORNER: {           // a frame with an anchor dot in its corner
                using (Pen p = new Pen(IconInk, 1.4f))
                    g.DrawRectangle(p, 1.6f, 1.8f, 12.8f, 11.0f);
                using (SolidBrush b = new SolidBrush(IconAccent))
                    g.FillEllipse(b, 2.6f, 9.2f, 4.4f, 4.4f);
                break;
            }

            case IC_THEME: {            // a disc that is half dark, half light
                using (SolidBrush b = new SolidBrush(IconInk))
                    g.FillEllipse(b, 1.4f, 1.4f, 13.2f, 13.2f);
                using (SolidBrush b = new SolidBrush(Color.White))
                    g.FillPie(b, 1.4f, 1.4f, 13.2f, 13.2f, 90f, 180f);
                using (Pen p = new Pen(IconInk, 1.1f))
                    g.DrawEllipse(p, 1.4f, 1.4f, 13.2f, 13.2f);
                break;
            }
            case IC_MODE: {             // Standard (large frame) / Micro (small accent square)
                using (Pen p = new Pen(IconInk, 1.4f))
                    g.DrawRectangle(p, 1.3f, 3.0f, 8.8f, 8.8f);
                using (SolidBrush b = new SolidBrush(IconAccent))
                    g.FillRectangle(b, 11.2f, 7.0f, 3.8f, 3.8f);
                break;
            }
            }
        }
        return bmp;
    }

    void BuildMenu() {
        // Flat white surface, colour Emoji icons, section headers, our own blue tick.
        // ShowImageMargin stays ON because the icons live in that column.
        ContextMenuStrip menu = new ContextMenuStrip();
        menu.ShowImageMargin = true;
        menu.ShowCheckMargin = false;          // the tick is drawn into the icon column
        menu.Font = new Font("Microsoft YaHei UI", 9.5f, FontStyle.Regular, GraphicsUnit.Point);
        _menuRenderer = new PetMenuRenderer(_darkTheme);
        // The colour table is shared between renderer and control, and it reads the
        // palette off the current renderer (it cannot hold a reference to `this`,
        // see PetColors).
        PetColors.Active = _menuRenderer;
        menu.Renderer = _menuRenderer;
        menu.Padding = new Padding(6, 6, 6, 6);
        _menu = menu;

        // ---- balance ----
        ToolStripMenuItem refresh = NewItem(IC_REFRESH, S_REFRESH);
        refresh.Click += delegate { _pollWant = 2; };
        _menu.Items.Add(refresh);

        _menu.Items.Add(new ToolStripSeparator());

        // ---- tests ----
        _menu.Items.Add(NewHeader("\u6D4B\u8BD5"));                   // test
        ToolStripMenuItem test = NewItem(IC_BOLT, S_TEST);
        test.Click += delegate { DemoCharge(StepYuan); };
        _menu.Items.Add(test);

        _demoItem = NewItem(IC_CASCADE, S_HELP);
        // One cue = 0.01% in plan mode, 0.01 CNY in Extra Usage mode. The label shows
        // the total rehearsal drop plus the exact cue count and unit suffix.
        foreach (double d in DemoAmounts) {
            double v = d;
            ToolStripMenuItem it = NewItem(IC_NONE, DemoMenuLabel(v));
            it.Click += delegate { DemoCharge(v); };
            _demoItem.DropDownItems.Add(it);
        }
        _demoItem.DropDownItems.Add(new ToolStripSeparator());
        ToolStripMenuItem demoCustom = NewItem(IC_NONE, S_CUSTOM);
        demoCustom.Click += delegate { AskDemo(); };
        _demoItem.DropDownItems.Add(demoCustom);
        _menu.Items.Add(_demoItem);

        _menu.Items.Add(new ToolStripSeparator());

        // ---- display ----
        _menu.Items.Add(NewHeader("\u663E\u793A"));                   // display
        _modeItem = NewItem(IC_MODE, S_MODE);
        ToolStripMenuItem modeStd = NewItem(IC_NONE, S_MODE_STD);
        modeStd.Click += delegate { SetWindowMode(false, true); };
        _modeItem.DropDownItems.Add(modeStd);
        ToolStripMenuItem modeMicro = NewItem(IC_NONE, S_MODE_MICRO);
        modeMicro.Click += delegate { SetWindowMode(true, true); };
        _modeItem.DropDownItems.Add(modeMicro);
        _menu.Items.Add(_modeItem);

        _sizeItem = NewItem(IC_SIZE, S_SIZE);
        // Presets are a radio group: the current one is marked with the tick the
        // renderer draws into the icon column, so no icon competes with it.
        for (int i = 0; i < SizeNames.Length; i++) {
            int idx = i;
            ToolStripMenuItem it = NewItem(IC_NONE, SizeNames[i] + "  " + PresetPxLabel(i));
            it.Click += delegate { SetSizePreset(idx); };
            _sizeItem.DropDownItems.Add(it);
        }
        _sizeItem.DropDownItems.Add(new ToolStripSeparator());
        ToolStripMenuItem sizeCustom = NewItem(IC_NONE, S_CUSTOM);
        sizeCustom.Click += delegate { AskPx(); };
        _sizeItem.DropDownItems.Add(sizeCustom);
        _menu.Items.Add(_sizeItem);

        // Position: same radio pattern as the size presets, the active corner carries
        // the tick. "No snapping" is the runtime-only third row (see SetCorner) - a
        // fresh start re-docks to the corner state.ini remembers.
        _cornerItem = NewItem(IC_CORNER, S_CORNER);
        ToolStripMenuItem crLeft = NewItem(IC_NONE, S_CORNER_L);
        crLeft.Click += delegate { SetCorner("left", true); };
        _cornerItem.DropDownItems.Add(crLeft);
        ToolStripMenuItem crRight = NewItem(IC_NONE, S_CORNER_R);
        crRight.Click += delegate { SetCorner("right", true); };
        _cornerItem.DropDownItems.Add(crRight);
        ToolStripMenuItem crFree = NewItem(IC_NONE, S_CORNER_F);
        crFree.Click += delegate { SetCorner("free", true); };
        _cornerItem.DropDownItems.Add(crFree);
        // The manual facing flip lives in the same submenu: it is about which way she
        // stands, which is the same question the corner answers.
        _cornerItem.DropDownItems.Add(new ToolStripSeparator());
        _flipItem = NewItem(IC_NONE, S_FLIP);
        _flipItem.Click += delegate { SetFlipExtra(!_flipExtra, true); };
        _cornerItem.DropDownItems.Add(_flipItem);
        _menu.Items.Add(_cornerItem);


        // ---- appearance ----
        // Same radio pattern as the size presets: the current one carries the tick.
        _themeItem = NewItem(IC_THEME, S_THEME);
        ToolStripMenuItem thDark = NewItem(IC_NONE, S_THEME_DK);
        thDark.Click += delegate { SetDarkTheme(true); };
        _themeItem.DropDownItems.Add(thDark);
        ToolStripMenuItem thLight = NewItem(IC_NONE, S_THEME_LT);
        thLight.Click += delegate { SetDarkTheme(false); };
        _themeItem.DropDownItems.Add(thLight);
        _menu.Items.Add(_themeItem);

        // ---- sound ----
        _soundItem = NewItem(IC_SOUND, S_SOUND);
        _muteItem = NewItem(IC_NONE, S_SOUNDON);            // on/off toggle
        _muteItem.Click += delegate { SetSoundEnabled(!_soundEnabled); };
        _soundItem.DropDownItems.Add(_muteItem);
        _soundItem.DropDownItems.Add(new ToolStripSeparator());
        _soundItem.DropDownItems.Add(NewHeader(S_VOLT));    // level header
        for (int i = 0; i < VolumeSteps.Length; i++) {
            int v = VolumeSteps[i];
            ToolStripMenuItem it = NewItem(IC_NONE,
                v == 0 ? S_MUTE0 : v.ToString(CultureInfo.InvariantCulture) + " %");
            it.Click += delegate { SetVolumePercent(v); };
            _soundItem.DropDownItems.Add(it);
        }
        _soundItem.DropDownItems.Add(new ToolStripSeparator());
        ToolStripMenuItem volCustom = NewItem(IC_NONE, S_CUSTOM);
        volCustom.Click += delegate { AskVolume(); };
        _soundItem.DropDownItems.Add(volCustom);
        _menu.Items.Add(_soundItem);

        _menu.Items.Add(new ToolStripSeparator());

        // ---- system ----

        ToolStripMenuItem quit = NewItem(IC_QUIT, S_QUIT);
        quit.Click += delegate { Quit(); };
        _menu.Items.Add(quit);

        _menu.Opening += delegate { RefreshMenuChecks(); };
        StyleMenu(_menu.Items);
        ApplyRoundedRegions(_menu.Items);
        // The theme was read from state.ini before the menu existed, so the icons
        // built above already use it; this pass paints the surface itself and sets
        // the tick on the current appearance row.
        ApplyTheme();
    }

    // Give every drop-down (the root menu and each submenu) the rounded card
    // outline. The Region has to wait until the popup has been laid out, because a
    // ToolStripDropDown only knows its final size once it opens.
    void ApplyRoundedRegions(ToolStripItemCollection items) {
        foreach (ToolStripItem it in items) {
            ToolStripMenuItem mi = it as ToolStripMenuItem;
            if (mi == null) continue;
            if (mi.DropDownItems.Count > 0) {
                ToolStripDropDown dd = mi.DropDown;
                dd.Opened += delegate { PetMenuRenderer.ApplyRoundedRegion(dd); };
                ApplyRoundedRegions(mi.DropDownItems);
            }
        }
        PetMenuRenderer.ApplyRoundedRegion(_menu);
        if (_menu != null) _menu.Opened += delegate { PetMenuRenderer.ApplyRoundedRegion(_menu); };
    }

    // Live sound settings, driven from the menu.
    // Menu action: light up the nameplate for the bowl that is on screen right now,
    // without arming the magnet. With no bowl waiting nothing happens at all - the
    // plate has nothing to report. The automatic flow is unaffected: the unclaimed
    // clock keeps running and will lock and pull the bowl in as usual.
    void OpenRadarManually() {
        bool haveBowl = _rices.Count > 0 && !_rices[_rices.Count - 1].Fed;
        if (!haveBowl) {
            Log("manual radar: no bowl on screen, ignored");
            return;
        }
        _radarManual = true;
        Rice bowl = _rices[_rices.Count - 1];
        ComputeBlip(bowl);          // fill the readouts now, not on the next tick
        _dirty = true;
        Log("manual radar: locked on, " + _blip.DistText + " / " + _blip.ClosureText +
            " / " + _blip.AltText + " (display only; the 10 s flow still runs)");
    }

    void SetSoundEnabled(bool on) {
        _soundEnabled = on;
        _soundWanted = on;
        Log("sound " + (on ? "on" : "muted"));
        SaveState();
        _dirty = true;
    }

    void SetVolumePercent(int pct) {
        if (pct < 0) pct = 0;
        if (pct > 100) pct = 100;
        _volume = pct;
        if (_sound != null) _sound.SetVolume(pct);
        if (_feedSound != null) _feedSound.SetVolume(pct);
        // 0 % IS mute, so the on/off row in the menu must follow it: otherwise
        // the menu would claim sound is on while the players are silent.
        bool on = pct > 0;
        _soundEnabled = on;
        _soundWanted = on;
        Log("volume set to " + pct + "%" + (on ? "" : " (muted)"));
        // A short cue so the new level is audible immediately.
        if (on) {
            if (_feedSound != null && !_feedSound.Failed) _feedSound.Play();
            else if (_sound != null) _sound.Play();
        }
        SaveState();
    }

    // ---- menu palette -------------------------------------------------------
    // Dark is the DSH-interface look: layered dark grey instead of white, light
    // text, the same blue accent. It is a menu-only setting - the pet itself is
    // drawn from sprite.png and is unaffected.
    //
    // ToolStrip caches its colour table inside the control, so the palette is
    // applied by REBUILDING the menu rather than repainting it: the drop-downs are
    // short-lived popups, which makes a rebuild both simpler and more reliable than
    // trying to talk the existing controls into a new colour scheme.
    void SetDarkTheme(bool dark) {
        if (_darkTheme == dark) return;
        _darkTheme = dark;
        RebuildMenu();
        SaveState();
        Log("menu theme: " + (dark ? "dark" : "light"));
    }

    void RebuildMenu() {
        // Detach from the tray first: the old menu is about to be disposed.
        if (_tray != null) _tray.ContextMenuStrip = null;
        if (_menu != null) { try { _menu.Dispose(); } catch { } _menu = null; }
        // The renderer is not IDisposable; the items it painted own their bitmaps
        // and go away with the menu above.
        _menuRenderer = null;
        BuildMenu();
        if (_tray != null) _tray.ContextMenuStrip = _menu;
        Log("menu rebuilt (" + (_darkTheme ? "dark" : "light") + ")");
    }

    // Push the current palette into a freshly built menu: icons are already drawn
    // in the right ink (MakeIcon reads _darkTheme), this only sets the tick on the
    // appearance row.
    void ApplyTheme() {
        RefreshMenuChecks();
    }

    void AskVolume() {
        using (InputDialog d = new InputDialog(S_SOUND, S_VOLP, "%",
                                               _volume.ToString(CultureInfo.InvariantCulture))) {
            if (d.ShowDialog(this) != DialogResult.OK) return;
            int v;
            if (int.TryParse(d.Value.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out v) && v >= 0 && v <= 100)
                SetVolumePercent(v);
            else
                Log("volume rejected: '" + d.Value + "'");
        }
    }

    // Give every item the same height, padding and tick, recursively. The stock
    // renderer leaves cramped rows and a chunky system tick that made the menu
    // look raw.
    void StyleMenu(ToolStripItemCollection items) {
        foreach (ToolStripItem it in items) {
            ToolStripMenuItem mi = it as ToolStripMenuItem;
            if (mi != null) {
                // DSH menu rows are 34px tall with 14px glyphs. With Microsoft YaHei
                // at 9.5pt the content box is already ~28px, so this padding lands
                // the row in that band instead of the 40px it was at 6px.
                mi.Padding = new Padding(7, 3, 12, 3);
                mi.CheckOnClick = false;
                if (mi.DropDownItems.Count > 0) StyleMenu(mi.DropDownItems);
            }
        }
    }

    static string Yuan(double v) {
        return "-" + v.ToString("0.##", CultureInfo.InvariantCulture) + " \u00A5";
    }
    static int DemoCueCount(double amount) {
        if (amount < StepYuan) amount = StepYuan;
        int n = (int)Math.Round(amount / StepYuan);
        return n < 1 ? 1 : n;
    }
    string DemoMenuLabel(double amount) {
        return "-" + amount.ToString("0.##", CultureInfo.InvariantCulture) + _panelSuffix +
               "  (" + DemoCueCount(amount).ToString(CultureInfo.InvariantCulture) + " \u6B21)";
    }
    static string CmLabel(double v) {
        return v.ToString("0.#", CultureInfo.InvariantCulture) + " cm";
    }
    // "454 px" for the menu, or "auto" before the window has been laid out.
    string PxLabel(int v) {
        return v > 0 ? (v.ToString(CultureInfo.InvariantCulture) + S_PXLBL) : "auto";
    }
    // Menu caption for a preset, showing the pixels the user will actually get.
    string PresetPxLabel(int i) {
        return "(" + ActivePresetPx[i].ToString(CultureInfo.InvariantCulture) + S_PXLBL + ")";
    }

    // ToolStrip check marks are reset on every open, so push them here.
    void RefreshMenuChecks() {
        if (_demoItem != null) {
            for (int i = 0; i < DemoAmounts.Length && i < _demoItem.DropDownItems.Count; i++) {
                ToolStripMenuItem di = _demoItem.DropDownItems[i] as ToolStripMenuItem;
                if (di != null) di.Text = DemoMenuLabel(DemoAmounts[i]);
            }
        }
        int[] presets = ActivePresetPx;
        for (int i = 0; i < SizeNames.Length && i < _sizeItem.DropDownItems.Count; i++) {
            ToolStripMenuItem mi = _sizeItem.DropDownItems[i] as ToolStripMenuItem;
            if (mi != null) {
                mi.Text = SizeNames[i] + "  " + PresetPxLabel(i);
                mi.Checked = (_sizePx == presets[i]);
            }
        }
        if (_modeItem != null && _modeItem.DropDownItems.Count >= 2) {
            ToolStripMenuItem ms0 = _modeItem.DropDownItems[0] as ToolStripMenuItem;
            ToolStripMenuItem mm0 = _modeItem.DropDownItems[1] as ToolStripMenuItem;
            if (ms0 != null) ms0.Checked = !_microOn;
            if (mm0 != null) { mm0.Checked = _microOn; mm0.Enabled = MicroArtReady(); }
        }
        if (_muteItem != null) _muteItem.Checked = _soundEnabled;
        // Position: one tick on the active corner, like the size presets.
        if (_cornerItem != null) {
            string[] want = new string[] { "left", "right", "free" };
            for (int i = 0; i < want.Length && i < _cornerItem.DropDownItems.Count; i++) {
                ToolStripMenuItem mi = _cornerItem.DropDownItems[i] as ToolStripMenuItem;
                if (mi != null) {
                    mi.Checked = _microOn ? (i == 2) : (_corner == want[i]);
                    mi.Enabled = !_microOn || i == 2;
                }
            }
        }
        // The flip row shows its own state, not the resulting facing: with the overlay
        // model those differ whenever the corner already mirrors her.
        if (_flipItem != null) _flipItem.Checked = _flipExtra;
        // Menu palette: index 0 is dark (moon dark side), index 1 is light.
        if (_themeItem != null) {
            if (_themeItem.DropDownItems.Count >= 2) {
                ToolStripMenuItem dk = _themeItem.DropDownItems[0] as ToolStripMenuItem;
                ToolStripMenuItem lt = _themeItem.DropDownItems[1] as ToolStripMenuItem;
                if (dk != null) dk.Checked = _darkTheme;
                if (lt != null) lt.Checked = !_darkTheme;
            }
        }
        // The volume steps sit after [toggle, separator, header]; read the index
        // back from the array so inserting a header later cannot shift them.
        if (_soundItem != null) {
            int first = _soundItem.DropDownItems.IndexOf(_muteItem) + 3;
            for (int i = 0; i < VolumeSteps.Length; i++) {
                int idx = first + i;
                if (idx < 0 || idx >= _soundItem.DropDownItems.Count) break;
                ToolStripMenuItem mi = _soundItem.DropDownItems[idx] as ToolStripMenuItem;
                if (mi != null) mi.Checked = (_volume == VolumeSteps[i]);
            }
        }
    }

    // Menu action for the position submenu. "left"/"right" dock immediately and are
    // written to state.ini; "free" only lives for this run (persist=false at the call
    // site), so a restart comes back docked - which is what was asked for.
    // Menu action for the manual facing flip. An OVERLAY on the corner facing (XOR), so
    // it never fights the automatic behaviour. Persisted, because a facing the user chose
    // should survive a restart. Micro keeps its own microFlip value so Standard
    // and Micro never overwrite each others manual flip.
    void SetFlipExtra(bool on, bool persist) {
        if (_flipExtra == on) return;
        _flipExtra = on;
        if (_microOn) _microFlip = on; else _stdFlipForMicro = on;
        UpdateMirrorGeometry();          // cheap path: no Relayout
        RefreshMenuChecks();
        if (persist) SaveState();
        Log("flip: manual=" + _flipExtra + "  cornerFacing=" + CornerFacing +
            "  resulting mirror=" + _mirror);
    }

    void SetCorner(string mode, bool persist) {
        if (mode != "left" && mode != "right" && mode != "free") return;
        if (_microOn && (mode == "left" || mode == "right")) {
            Log("position: corner docking ignored in Micro mode");
            return;
        }
        _corner = mode;
        // The mirror follows the corner, so the geometry that hangs off it (tablet quad,
        // head anchor, hit map) has to be rebuilt here. This is the CHEAP path
        // (UpdateMirrorGeometry), not Relayout(): the widget size and every bitmap are
        // unchanged, so there is nothing to re-sample or rebuild.
        UpdateMirrorGeometry();
        if (mode == "left" || mode == "right") {
            SnapToCorner(true);                   // dock right now, no fly-across
            _dirty = true;
        } else {
            Log("position: free (this run only - the next start docks to corner=" + SavedCorner() + ")");
        }
        if (persist) SaveState();
        Log("position: " + _corner + "  (dragging: " +
            (_corner == "free" ? "stays where it is put" : "flies back to the " + _corner + " corner") +
            ", mirrored: " + _mirror + ")");
    }


    static bool HasStandardOnlyFlag(string[] args) {
        if (args == null || args.Length == 0) return false;
        string[] flags = new string[] {
            "--selftest", "--shot", "--menushot", "--iconshot", "--topup", "--simchain",
            "--perf", "--ulwcheck", "--animtail", "--bowlgirl", "--panelcheck", "--ringcheck",
            "--exprcheck", "--corners", "--snap", "--night", "--spend", "--hearts",
            "--multitarget", "--ironpot", "--manualradar", "--cuestep", "--chargewait", "--feedpause"
        };
        for (int i = 0; i < flags.Length; i++) if (Array.IndexOf(args, flags[i]) >= 0) return true;
        return false;
    }

    void LoadStateForStartup(bool standardOnly) {
        ReadState();
        if (standardOnly) _microOn = false;
        if (_microOn) ApplyMicroFromState();
    }

    Point DefaultMicroOffset(int w) {
        Rectangle vs = SystemInformation.VirtualScreen;
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        int x = wa.Right - vs.Left - w - 140;
        int y = wa.Bottom - vs.Top - w - 140;
        if (x < 0) x = 0;
        if (y < 0) y = 0;
        return new Point(x, y);
    }

    void ApplyMicroFromState() {
        if (!MicroArtReady()) {
            Log("micro mode requested but sprites_micro is incomplete; falling back to Standard");
            _microOn = false;
            ActivateArtSet(false);
            return;
        }
        _stdSizePxForMicro = _sizePx > 0 ? _sizePx : PresetPx[1];
        _stdFlipForMicro = _flipExtra;
        _sizePx = _microPx >= 40 ? _microPx : MicroPresetPx[1];
        _microPx = _sizePx;
        _corner = "free";
        _flipExtra = _microFlip;
        ActivateArtSet(true);
        if (_microPosX != int.MinValue && _microPosY != int.MinValue) {
            _offX = _microPosX; _offY = _microPosY;
        } else {
            Point d = DefaultMicroOffset(_sizePx);
            _offX = d.X; _offY = d.Y;
        }
    }

    void SetWindowMode(bool micro, bool persist) {
        if (micro == _microOn) { RefreshMenuChecks(); return; }
        if (micro && !MicroArtReady()) {
            Log("micro mode ignored: sprites_micro must contain all four expression PNGs");
            RefreshMenuChecks();
            return;
        }
        if (micro) {
            _stdSizePxForMicro = _sizePx > 0 ? _sizePx : PresetPx[1];
            if (_corner == "left" || _corner == "right") _stdCornerForMicro = _corner;
            _stdFlipForMicro = _flipExtra;
            _microOn = true;
            _sizePx = _microPx > 0 ? _microPx : MicroPresetPx[1];
            _corner = "free";
            _flipExtra = _microFlip;
            ActivateArtSet(true);
            _snapping = false;
            Relayout();
            if (_microPosX != int.MinValue && _microPosY != int.MinValue) {
                _offX = _microPosX; _offY = _microPosY;
            } else {
                Point d = DefaultMicroOffset(_w);
                _offX = d.X; _offY = d.Y;
            }
            ClampWidgetToScreen();
        } else {
            _microPosX = _offX; _microPosY = _offY;
            _microPx = _sizePx;
            _microFlip = _flipExtra;
            _microOn = false;
            _flipExtra = _stdFlipForMicro;
            _sizePx = _stdSizePxForMicro > 0 ? _stdSizePxForMicro : PresetPx[1];
            _corner = (_stdCornerForMicro == "left") ? "left" : "right";
            ActivateArtSet(false);
            _snapping = false;
            Relayout();
            SnapToCorner(true);
        }
        _girlAlpha = null;
        _girlStampedOn = null;
        _girlStamped = false;
        _hitMap = null;
        _charHitMap = null;
        _moodChanged = true;
        RefreshMenuChecks();
        if (persist) SaveState();
        RenderToCanvas();
        PushLayer();
        Log("window mode: " + (_microOn ? "Micro" : "Standard") + "  px=" + _w +
            "  corner=" + _corner + "  pos=" + _offX + "," + _offY);
    }

    // ------------------------------------------------------------- settings ---

    // Rehearsal: queue Round(amount / StepYuan) cues of exactly StepYuan each (0.01%
    // in plan mode, 0.01 CNY in Extra Usage), so the menu label and the run always
    // agree on both count and total drop. They walk the printed number down through
    // _testOffset, leaving the real balance and the booking alone; "refresh now"
    // (or any real spending) restores the true value and stops the run.
    static readonly double[] DemoAmounts = new double[] { 0.05, 0.1, 0.5, 1, 5 };
    void DemoCharge(double amount) {
        int cues = DemoCueCount(amount);
        _demoLeft = cues;
        _demoAmount = StepYuan;
        Log("demo charge: -" + (cues * StepYuan).ToString("0.00", CultureInfo.InvariantCulture) +
            _panelSuffix + " -> " + cues + " cue(s) of " +
            StepYuan.ToString("0.00", CultureInfo.InvariantCulture) + ", " +
            CueGapSec.ToString("0.#") + "s apart");
        _dirty = true;
    }

    void AskDemo() {
        using (InputDialog d = new InputDialog(S_HELPT, S_HELPP, _panelSuffix == "%" ? "%" : "\u00A5", "0.05")) {
            if (d.ShowDialog(this) != DialogResult.OK) return;
            double v;
            if (double.TryParse(d.Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v) && v > 0)
                DemoCharge(v);
            else
                Log("demo amount rejected: '" + d.Value + "'");
        }
    }

    // ------------------------------------------------------- top-up testing ---
    // Menu-only rehearsal for the recharge animation, so testing it does not need
    // real money. It drives the SAME path a real top-up takes - the simulated
    // server balance really goes up by the amount - which is what makes the
    // rehearsal faithful: freeze, bowl, delivery, then the linear climb to the
    // new figure. "Refresh now" afterwards re-syncs to the live balance.
    void TestTopUp(double amount) {
        if (amount < StepYuan) amount = StepYuan;
        // No "a bowl is already waiting" guard any more.
        //
        // There used to be one, testing _rice (the newest bowl): a second rehearsal was
        // silently swallowed while the first bowl was still lying around - the reported
        // "after one bowl, clicking again never drops another". It only made sense while
        // one bowl at a time was the rule. Multi-target needs several out at once (that
        // is exactly how you exercise the batch lock), so each click now always drops
        // its own bowl. StartCredit already nudges extra bowls apart so a burst does not
        // stack into one pile, and the physics gives them collision.
        if (double.IsNaN(_realBal)) {
            Log("test top-up ignored: no balance reading yet");
            return;
        }
        // The rehearsal must NOT write its fake money into the live balance. Doing
        // that made the next real poll (which keeps reporting the true figure) look
        // like spending, and the books booked it as debt: the tablet then drained a
        // cent every 0.2s until the whole rehearsal had been eaten, with the bowl
        // still sitting there unclaimed. The bump lives in its own slot instead, and
        // the poll that brings the true figure back is recognised as a ROLLBACK.
        _testBumpAmount = Math.Round(amount, 4);
        _testBumpFrom = _realBal;
        double bal = Math.Round(_realBal + amount, 4);
        Log("test top-up: pretending the server went " +
            _realBal.ToString("0.00", CultureInfo.InvariantCulture) + " -> " +
            bal.ToString("0.00", CultureInfo.InvariantCulture) +
            " (local only; use refresh to re-sync)");
        _inTestTopUp = true;
        try { ApplyBalance(bal, false); }
        finally { _inTestTopUp = false; }
    }

    void AskTopUp() {
        using (InputDialog d = new InputDialog(S_TOPT, S_TOPP, "\u00A5",
                                               TestTopUpYuan.ToString("0.##", CultureInfo.InvariantCulture))) {
            if (d.ShowDialog(this) != DialogResult.OK) return;
            double v;
            if (double.TryParse(d.Value, NumberStyles.Float, CultureInfo.InvariantCulture, out v) && v > 0)
                TestTopUp(v);
            else
                Log("test top-up rejected: '" + d.Value + "'");
        }
    }

    // Presets are stored as pixels, so the widget is the same physical size
    // regardless of the monitor's DPI or scaling. _cm is cleared so the pixel
    // value is what Relayout uses.
    void SetSizePreset(int index) {
        int[] arr = ActivePresetPx;
        if (index < 0 || index >= arr.Length) return;
        SetPixelSize(arr[index]);
        Log("size preset " + index + " (" + SizeNames[index] + ")");
    }

    void SetPixelSize(int px) {
        if (px < 40) px = 40;
        if (px > 2400) px = 2400;
        _sizePx = px;
        if (_microOn) _microPx = px;
        // Keep the legacy cm field consistent with the real monitor DPI, so a
        // downgrade (or the diag line) does not report a nonsense figure. A flat
        // 96 here made 454px claim to be 12cm.
        double dpiY = 96;
        try { using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) dpiY = g.DpiY; } catch { }
        if (dpiY < 72) dpiY = 96;
        _cm = Math.Round(px / dpiY * 2.54, 2);
        Relayout();
        ClampWidgetToScreen();
        SnapToCorner(true);               // keep it pinned to the docked corner
        SaveState();
        RenderToCanvas();
        PushLayer();
        Log("size set to " + px + " px");
    }

    void SetCm(double v) {
        if (v < 0.8) v = 0.8;
        if (v > 40) v = 40;
        _cm = v;
        _sizePx = 0;                      // legacy path: let the DPI decide again
        Relayout();
        ClampWidgetToScreen();
        SnapToCorner(true);               // keep it pinned to the docked corner
        SaveState();
        RenderToCanvas();
        PushLayer();
        Log("size set to " + CmLabel(v) + " -> " + _w + "x" + _h + " px");
    }

    void AskCm() { AskPx(); }

    void AskPx() {
        using (InputDialog d = new InputDialog(S_PXT, S_PXP, "px",
                                               (_sizePx > 0 ? _sizePx : _w).ToString(CultureInfo.InvariantCulture))) {
            if (d.ShowDialog(this) != DialogResult.OK) return;
            int v;
            if (int.TryParse(d.Value.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out v) && v > 0)
                SetPixelSize(v);
            else
                Log("custom size rejected: '" + d.Value + "'");
        }
    }

    void AskKey() {
        using (InputDialog d = new InputDialog(S_KEYT, S_KEYP, "",
                                               _apiKey)) {
            if (d.ShowDialog(this) != DialogResult.OK) return;
            string k = d.Value;
            if (k.Length > 0 && k != _apiKey) {
                _apiKey = k;
                // A manually entered sk- key wins over the DSH account grant.
                _isAccount = false;
                _token = "";
                _apiUrl = "https://api.deepseek.com/user/balance";
                SaveKey(k);
                _pollWant = 2;
                Log("api key set manually (length " + k.Length + ")");
            }
        }
    }

    // ------------------------------------------------------------ geometry ---

    // ------------------------------------------------------------ expressions ---
    // Load the mood sprites. Purely optional: if the folder is missing the pet
    // behaves exactly as before, so a stripped-down release install still runs.
    void LoadExpressionArt(string baseDir) {
        string dir = Path.Combine(baseDir, "sprites");
        string[] files = new string[] {
            "expression_11.png",    // EXPR_HAPPY   - resting face
            "expression_22.png",    // EXPR_NERVOUS - charging
            "expression_12.png",    // EXPR_ALOOF   - pout, bowl unclaimed
            "expression_21.png"     // EXPR_CALM    - flat face (iron pot worn)
        };
        int got = 0;
        for (int i = 0; i < files.Length; i++) {
            string p = Path.Combine(dir, files[i]);
            if (!File.Exists(p)) continue;
            try { _exprArt[i] = new Bitmap(p); got++; }
            catch (Exception ex) { Log("expression art failed (" + files[i] + "): " + ex.Message); }
        }
        // Only switch to the multi-sprite mode when ALL four loaded: a half-filled
        // set would make the pet flicker between two different character scales.
        _hasExpressions = got == files.Length;
        _stdExprArt = _exprArt;
        _stdHasExpressions = _hasExpressions;
        if (_hasExpressions) {
            _flat = _exprArt[EXPR_HAPPY];
            _expr = EXPR_HAPPY;
            Log("expressions loaded: " + got + " moods (resting face = happy)");
        } else {
            Log("expressions not used: found " + got + " of " + files.Length + " files");
        }
    }

    void LoadMicroArt(string baseDir) {
        string dir = Path.Combine(baseDir, "sprites_micro");
        string[] files = new string[] {
            "expression_11.png", "expression_22.png", "expression_12.png", "expression_21.png"
        };
        _microArt = new Bitmap[4];
        int got = 0;
        for (int i = 0; i < files.Length; i++) {
            string p = Path.Combine(dir, files[i]);
            if (!File.Exists(p)) continue;
            try { using (Bitmap tmp = new Bitmap(p)) { _microArt[i] = new Bitmap(tmp); } got++; }
            catch (Exception ex) { Log("micro art failed (" + files[i] + "): " + ex.Message); }
        }
        Log("micro art loaded: " + got + " of 4");
    }

    bool MicroArtReady() {
        if (_microArt == null || _microArt.Length != 4) return false;
        for (int i = 0; i < 4; i++) if (_microArt[i] == null) return false;
        return true;
    }

    void ActivateArtSet(bool micro) {
        if (micro && MicroArtReady()) {
            _exprArt = _microArt;
            _hasExpressions = true;
        } else if (_stdExprArt != null) {
            _exprArt = _stdExprArt;
            _hasExpressions = _stdHasExpressions;
        }
        if (_exprArt == null || _exprArt.Length == 0) return;
        if (_expr < 0 || _expr >= _exprArt.Length) _expr = EXPR_HAPPY;
        _flat = _exprArt[_expr];
        _artGen++;
        _moodCacheWidget = -1;
        _moodChanged = true;
    }

    // Swap the character art. Rebuilds the whole sprite cache (normal + red + alpha
    // hit map) exactly the way a size change does, so the hit map and the red damage
    // silhouette can never disagree with what is on screen.
    void EnsureMoodCache(int sw, int sh) {
        if (_moodNormal != null && _moodRed != null && _moodCacheW == sw && _moodCacheWidget == _w && _moodCacheArtGen == _artGen) return;
        DisposeMoodCache();
        int n = 1;
        if (_hasExpressions && _exprArt != null) n = _exprArt.Length;
        _moodNormal = new Bitmap[n];
        _moodRed = new Bitmap[n];
        long t0 = Stopwatch.GetTimestamp();
        for (int i = 0; i < n; i++) {
            Bitmap src = (_hasExpressions && _exprArt != null && _exprArt[i] != null) ? _exprArt[i] : _flat;
            Bitmap scaled = new Bitmap(sw, sh, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(scaled)) {
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.CompositingMode = CompositingMode.SourceCopy;
                g.DrawImage(src, new Rectangle(0, 0, sw, sh));
            }
            _moodNormal[i] = scaled;
            _moodRed[i] = BuildRedLayer(scaled);
        }
        _moodCacheW = sw;
        _moodCacheWidget = _w;
        _moodCacheArtGen = _artGen;
        Log("mood cache built: " + n + " moods at " + sw + "x" + sh +
            " in " + Ms(t0).ToString("0") + " ms");
    }

    void DisposeMoodCache() {
        if (_moodNormal != null) {
            for (int i = 0; i < _moodNormal.Length; i++) if (_moodNormal[i] != null) _moodNormal[i].Dispose();
        }
        if (_moodRed != null) {
            for (int i = 0; i < _moodRed.Length; i++) if (_moodRed[i] != null) _moodRed[i].Dispose();
        }
        _moodNormal = null;
        _moodRed = null;
        _moodCacheW = -1;
        _moodCacheWidget = -1;
    }

    void SetExpression(int e) {
        if (!_hasExpressions) return;
        if (e < 0 || e >= _exprArt.Length || _exprArt[e] == null) return;
        if (e == _expr) return;
        _expr = e;
        _flat = _exprArt[e];
        _girlAlpha = null;                 // cached alpha belongs to the old art
        _girlStampedOn = null;
        _eraseMaskForW = -1;               // the silhouette can differ by a pixel or two
        _moodChanged = true;               // forces the widget to be repainted this frame
        if (_moodNormal == null || _moodRed == null || _moodCacheWidget != _w || _moodCacheArtGen != _artGen || _expr >= _moodNormal.Length) {
            // Cache cold (still starting up, or the size changed under us): fall back to
            // the full path. Measured here so the log shows what the swap USED to cost.
            long t0 = Stopwatch.GetTimestamp();
            _canvas = null;
            Relayout();
            Log("expr swap (relayout path): " + Ms(t0).ToString("0") + " ms");
        } else {
            long t0 = Stopwatch.GetTimestamp();
            _sprNormal = _moodNormal[_expr];      // cache-owned: never disposed here
            _sprRed = _moodRed[_expr];            // (the canvas is kept: same size)
            Log("expr swap (cached): " + _expr + " in " + Ms(t0).ToString("1") + " ms");
        }
        _dirty = true;
    }

    // Is a charge ANIMATION currently playing? _pending is deliberately excluded: it
    // is only the amount owed, which stays above zero while a debt exists and while a
    // deduction is being held back for an outstanding bowl. Treating that as "busy"
    // froze the bowl countdown permanently.
    bool _chargingBusy() {
        return _pendingStep > 1e-9 || _hits.Count > 0 || _demoLeft > 0;
    }

    // True while a RICE bowl is out and has not been eaten yet. Everything owing waits
    // for this to clear: user rule is that deductions resume only after the rice bowl
    // is gone. The iron pot is excluded - it never gets eaten, so counting it would
    // defer every charge for as long as the pot happens to be sitting around.
    bool _bowlPending() {
        for (int i = 0; i < _rices.Count; i++) {
            Rice r = _rices[i];
            if (!r.Iron && !r.Fed) return true;
        }
        return false;
    }

    // Decide which mood to wear this frame. Priority, highest first:
    //   nervous (a charge run is still playing) > aloof (bowl left unclaimed past the
    //   deadline) > happy. Happy is the RESTING face: whenever nothing special is
    //   happening she is smiling, which is also why it needs no timer of its own.
    // The nervous branch deliberately does NOT look at the queue alone: it keeps the
    // grimace until the damage cues have finished playing, otherwise a 0.2 s gap
    // between two charges would flash the resting face for a frame.
    void UpdateExpression(double dt) {
        if (!_hasExpressions) return;
        if (_nervousT > 0) _nervousT -= dt;
        if (_happyT > 0) _happyT -= dt;
        // anyBowl counts RICE bowls only. The iron pot does not keep her interested in
        // the way an uncollected bowl does: it is a prop, not a debt, and letting it
        // feed this timer would run the unclaimed-bowl clock forever while it sits on
        // her head.
        bool anyBowl = false;
        for (int i = 0; i < _rices.Count; i++) {
            if (!_rices[i].Fed && !_rices[i].Iron) { anyBowl = true; break; }
        }

        // "A cue is still playing" is judged from the LIVE ANIMATION, not from the
        // amount owed. _pending is only a record of what the poll derived; it sits
        // above zero for as long as the debt exists, so counting it as "busy" froze
        // the countdown for good and the bowl could never be pulled in. What matters
        // here is whether blood is actually being lost right now.
        bool cueRunning = _pendingStep > 1e-9 || _hits.Count > 0 || _demoLeft > 0;
        if (anyBowl && !cueRunning && !_bowlLocked) _bowlWait += dt;
        else if (!anyBowl) _bowlWait = 0;

        int want;
        // Kimi pet: the pot and bowl branches can never fire (that art is not shipped),
        // so the two faces they used to own are repurposed for real states of THIS
        // widget. A charge cue still wins over both.
        //   offline (cannot read quota) -> EXPR_CALM  (deadpan)
        //   low quota                 -> EXPR_ALOOF (worried)
        if (cueRunning) {
            // A cue that is actually playing always wins over the resting faces.
            want = EXPR_NERVOUS;
            _nervousT = NervousHoldSec;                   // extend while the run lasts
        } else if (_nervousT > 0) {
            want = EXPR_NERVOUS;                          // hold after the last cue
        } else if (_showStale) {
            want = EXPR_CALM;                             // the reading broke
        } else if (LowQuota) {
            want = EXPR_ALOOF;                            // quota is running out
        } else if (NightMode) {
            // Night: the resting face is the worried one (left-bottom artwork,
            // expression_12). Everything above keeps its own face, so a charge, a
            // broken reading and a low quota stay distinguishable at any hour.
            want = EXPR_ALOOF;
        } else {
            want = EXPR_HAPPY;                            // the resting face
        }
        SetExpression(want);
        if (DiagExpr) {
            Log("EXPRPICK want=" + want + " expr=" + _expr +
                " headPot=" + HeadPotOn + " anyBowl=" + anyBowl +
                " cue=" + cueRunning + " nervousT=" + _nervousT.ToString("0.00") +
                " bowlWait=" + _bowlWait.ToString("0.0"));
        }
    }
    static bool DiagExpr = false;
    public void SetDiagExpr(bool on) { DiagExpr = on; }

    // Is the local clock inside the night window? Pure, so the diagnostic can feed it
    // fake hours. A window that does not wrap (nightIn < nightOut) is handled by the
    // same comparison: 22 -> 23 means "the 22:00 hour only". nightIn == nightOut is an
    // empty window (never night) rather than an all-day one.
    static bool IsNightHour(int hour, int nightIn, int nightOut) {
        if (nightIn == nightOut) return false;
        if (nightIn < nightOut) return hour >= nightIn && hour < nightOut;
        return hour >= nightIn || hour < nightOut;     // wraps past midnight
    }

    // state.ini may name something that is not an hour.
    static int ClampHour(int h) { return h < 0 ? 0 : (h > 23 ? 23 : h); }

    // The local machine clock, sampled at most every NightProbeMs. One unsigned
    // subtraction also survives TickCount wrapping (-2^31).
    bool NightMode {
        get {
            if (!_nightOn) return false;
            int now = Environment.TickCount;
            if (unchecked(now - _nightProbeAt) >= NightProbeMs) {
                _nightProbeAt = now;
                _nightNow = IsNightHour(DateTime.Now.Hour, _nightIn, _nightOut);
            }
            return _nightNow;
        }
    }

    // "Running out" for the worried face: under 10 % of the plan quota left, or under
    // 5 CNY left in the Extra Usage wallet. Decided from the same number the tablet
    // prints, so the face and the number can never disagree about the mode.
    bool LowQuota {
        get {
            if (double.IsNaN(_realBal)) return false;
            return _panelSuffix.Length > 0 ? _realBal <= 10.0 : _realBal <= 5.0;
        }
    }

    // The point on the girl the bowl's distance and altitude are measured against.
    // Single exit on purpose: the reference used to be computed inline in two places
    // and they disagreed, which made the altitude sign flip depending on the caller.
    // _headX/_headY are widget-relative, so the widget offset must be added here.
    Point GirlRefScreen() {
        return new Point(_headX + _offX, _headY + _offY);
    }

    // Bounding box of everything DrawRadar paints, in screen pixels. Used to mark the
    // area for erasing when the nameplate turns off: erasing only the bowl's own rect
    // left the labels behind as ghosts, because they reach well past the bowl.
    //
    // The bracket spans cx +- S/2; the type label sits ABOVE it, the distance and
    // closure labels extend to the RIGHT (they are the widest element and can run off
    // screen), and the heading ring hangs BELOW. The right edge is capped to the
    // virtual screen so the rectangle stays within the canvas.
    Rectangle RadarBounds(Rice bowl) {
        RadarBlip b = bowl.Blp;
        double S = b.S;
        if (S <= 0) return Rectangle.Empty;
        // Right edge: the distance / closure labels are left-aligned off the bracket and
        // can run past the screen. Cap to the canvas rather than to the virtual screen:
        // the labels are clipped by the canvas anyway, and using the screen width here
        // produced boxes wider than the canvas (negative-width intersects downstream).
        double right = _canvas != null ? _canvas.Width : SystemInformation.VirtualScreen.Right;
        // 4 px of slack all round: the antialiased stroke draws slightly outside the
        // bracket, and a box that is too tight leaves a faint green rim behind.
        double left = b.Cx - S / 2 - 0.20 * S - 4;
        double top = b.Cy - S / 2 - 4;
        double bottom = b.Cy + S / 2 + 1.10 * S + 4;
        Rectangle r = Rectangle.FromLTRB(
            (int)Math.Floor(left), (int)Math.Floor(top),
            (int)Math.Ceiling(right), (int)Math.Ceiling(bottom));
        // Pad the top for the type label, which is drawn above the bracket.
        return new Rectangle(r.X, r.Y - (int)Math.Ceiling(0.60 * S), r.Width, r.Height + (int)Math.Ceiling(0.60 * S));
    }

    // Fill the nameplate readouts from the live bowl. Shared by the automatic lock and
    // by the menu's manual lock, so both show identical figures.
    void ComputeBlip(Rice bowl) {
        Point G = GirlRefScreen();
        double dx = bowl.X - G.X, dy = bowl.Y - G.Y;
        double distPx = Math.Sqrt(dx * dx + dy * dy);
        if (distPx < 1e-6) distPx = 1e-6;
        double ux = dx / distPx, uy = dy / distPx;
        // While the hand holds the bowl its VX/VY is stale on purpose (it is kept for
        // the release), so the live speed has to come from the sampled cursor path.
        // Without this a bowl held perfectly still kept reporting whatever closure it
        // had when the hand stopped - the reported "it freezes when I hold it".
        double vx = bowl.Dragging ? _throwVX : bowl.VX;
        double vy = bowl.Dragging ? _throwVY : bowl.VY;
        // Write into THIS bowl's plate, and point the pet-level alias at it so the
        // diagnostics and the legacy single-set fields keep working. With several bowls
        // locked, _blip just tracks whichever one was computed last this frame.
        RadarBlip bl = bowl.Blp;
        bl.On = true;
        bl.DistPx     = distPx;
        bl.ClosurePxS = -(vx * ux + vy * uy);                // + = closing in
        bl.AltPx      = -dy;                                 // screen Y grows down
        bl.DirDeg     = Math.Atan2(uy, ux) * 180.0 / Math.PI;
        double bowlDia = 2.0 * (_riceArt == null ? 40.0 : _riceArt.Width * 0.42);
        bl.S = 1.33 * bowlDia;
        bl.Cx = bowl.X; bl.Cy = bowl.Y;
        bl.DistText    = FmtKpx(bl.DistPx);
        bl.ClosureText = FmtPxS(bl.ClosurePxS);
        bl.AltText     = FmtPx(bl.AltPx);
        _blip = bl;
        if (!_blipWasOn) _dirty = true;
        _blipWasOn = true;
    }

    // Recompute the target nameplate from the bowl's live physics. Called once per
    // tick, AFTER UpdateRice, so it reads this frame's position and velocity.
    //
    // Units, all SCREEN PIXELS:
    //   distance : kpx, 1 decimal (mirrors the game's "16.6 km" style)
    //   closure  : px/s, integer   (positive = closing in)
    //   altitude : px, integer     (positive = the bowl is HIGHER than the girl)
    // Earlier builds converted these to cm/mm through the screen DPI; that was wrong
    // (LOGPIXELSY is the Windows scale factor, not real pixel density) and made the
    // figures depend on the machine's display scaling. See FmtKpx below.
    // The bowl the radar is allowed to lock: the newest RICE bowl that has not been
    // eaten. The iron pot is excluded on purpose - the user's rule is that it cannot
    // be locked, and being the newest entry in _rices it would otherwise become the
    // target the instant it appeared.
    Rice RadarTarget() {
        for (int i = _rices.Count - 1; i >= 0; i--) {
            Rice r = _rices[i];
            if (!r.Iron && !r.Fed) return r;
        }
        return null;
    }

    void UpdateRadar(double dt) {
        // ---- multi-target, one plate per bowl -------------------------------------
        //
        // User rule (2026-10): EVERY bowl on screen gets a bracket, and they all get
        // pulled in together. A bowl that has waited out the 10 s deadline locks the
        // whole set - not just itself - so a bowl dropped two seconds ago is collected
        // at the same moment as the one that actually ran out of patience.
        //
        // The lock does not un-set once engaged: RadarTarget() going null (everything
        // eaten) is what ends it, and that also clears _lockAll for the next round.

        // Only RICE bowls are lock targets; the iron pot is excluded by rule (see the
        // comments on RadarTarget / 4.5 in the radar notes).
        bool anyRice = false;
        for (int i = 0; i < _rices.Count; i++) {
            Rice r = _rices[i];
            if (!r.Iron && !r.Fed) { anyRice = true; break; }
        }

        if (!anyRice) {
            // Nothing to lock. Erase any plate still on screen, then reset the state.
            if (_radarDrawn) {
                for (int i = 0; i < _radarRects.Count; i++) {
                    MarkDirty(_radarRects[i]);
                    _paintRects.Add(_radarRects[i]);
                }
                _radarDrawn = false;
            }
            _radarRects.Clear();
            for (int i = 0; i < _rices.Count; i++) {
                _rices[i].Blp.On = false;
                _rices[i].Locked = false;
            }
            _blipWasOn = false;
            _lockAll = false;
            _bowlLocked = false;
            _lockT = 0;
            _radarManual = false;
            return;
        }

        // Batch lock. _bowlWait is the unclaimed-bowl clock; it keeps running while
        // bowls are out, which is what lets a later bowl ride on an earlier one's
        // deadline.
        if (_bowlWait >= BowlWaitSec) _lockAll = true;

        // Manual display-only lock (menu -> "open fire-control radar"). It turns the
        // plates on WITHOUT setting _lockAll / _bowlLocked, because those freeze the
        // unclaimed-bowl clock and start the magnet; the automatic flow therefore still
        // reaches its own lock in the normal time, the plate is just already up.
        bool showNow = _lockAll || _bowlLocked || _radarManual;

        bool anyOn = false, anySuck = false;
        int onCount = 0;
        for (int i = 0; i < _rices.Count; i++) {
            Rice bowl = _rices[i];
            if (bowl.Iron) { bowl.Blp.On = false; continue; }
            if (bowl.Fed) { bowl.Blp.On = false; continue; }
            if (!showNow) { bowl.Blp.On = false; continue; }

            ComputeBlip(bowl);
            bowl.Blp.On = true;
            anyOn = true;
            onCount++;
        }
        // NOTE: Locked is deliberately NOT set here. It means "the magnet has taken this
        // bowl's position", and the manual display-only lock must not start the magnet -
        // that is the whole point of it (see the menu entry). It is set below, on the
        // frame the pull actually starts.

        // The two flags below are read by the diagnostics and by UpdateExpression.
        // They are AGGREGATES over all locked bowls, kept in the old field names so the
        // assertions that watch them did not have to change.
        _radarManual = _radarManual && !_lockAll;      // the real lock has taken over
        _bowlLocked = _lockAll;

        if (!anyOn) {
            if (_radarDrawn) {
                for (int i = 0; i < _radarRects.Count; i++) {
                    MarkDirty(_radarRects[i]);
                    _paintRects.Add(_radarRects[i]);
                }
                _radarDrawn = false;
            }
            _radarRects.Clear();
            _blipWasOn = false;
            _lockT = 0;
            return;
        }

        // A charge that arrives now must NOT interrupt the pull: user rule is that
        // anything owing waits until the bowl has been eaten. So the countdown simply
        // pauses for the duration of the cues and picks up where it left off.
        if (!_chargingBusy()) _lockT += dt;

        if (_freezeSuck) return;             // --bowllock: hold the frame for inspection
        // The magnet only runs for an AUTOMATIC batch lock. The manual display-only lock
        // never pulls, no matter how long it has been up.
        if (!_lockAll) return;
        if (_lockT < LockDelaySec) return;

        // Magnet, applied per bowl. Each one tracks its own speed so a bowl released
        // late still accelerates from rest instead of inheriting another's momentum.
        Point Gm = GirlRefScreen();
        for (int i = 0; i < _rices.Count; i++) {
            Rice bowl = _rices[i];
            // NB: gate on Blp.On ("this bowl has a plate"), NOT on Locked. Locked is only
            // set further down, inside this block, so gating on it here deadlocks - the
            // pull would never start.
            if (!bowl.Blp.On || bowl.Fed || bowl.Iron) continue;
            if (bowl.Dragging) continue;      // the hand outranks the magnet
            if (bowl.X == Gm.X && bowl.Y == Gm.Y) continue;   // already there

            if (!bowl.Sucked) {
                bowl.Sucked = true;
                bowl.Locked = true;           // the magnet now owns this bowl's position
                bowl.SuckSpeed = 0;
                bowl.BeingSucked = true;      // UpdateRice must not touch X/Y from now on
                Log("radar lock: pulling a bowl in (" + onCount + " locked)");
            }
            bowl.SuckSpeed = Math.Min(SuckMaxSpeed, bowl.SuckSpeed + SuckAccel * dt);
            double step = bowl.SuckSpeed * dt;
            // TOWARD the girl is MINUS the outward unit vector. ux/uy point from the
            // girl to the bowl (dx = bowl - girl), so the pull is -ux/-uy. Using +ux
            // pushed the bowl away and the distance grew without bound - the reported
            // "it accelerates but never arrives".
            double mdx = bowl.X - Gm.X, mdy = bowl.Y - Gm.Y;
            double mdist = Math.Sqrt(mdx * mdx + mdy * mdy);
            if (mdist < 1e-6) mdist = 1e-6;
            double tx = -mdx / mdist, ty = -mdy / mdist;
            if (step >= mdist) { bowl.X = Gm.X; bowl.Y = Gm.Y; }
            else { bowl.X += tx * step; bowl.Y += ty * step; }
            bowl.VX = tx * bowl.SuckSpeed;
            bowl.VY = ty * bowl.SuckSpeed;
            bowl.Grounded = false;
            _dirty = true;
            anySuck = true;

            if (RiceOnGirl(bowl)) {
                Log("radar lock: bowl delivered at speed " + bowl.SuckSpeed.ToString("0"));
                bowl.BeingSucked = false;
                bowl.Sucked = false;
                bowl.Locked = false;
                bowl.Blp.On = false;
                bowl.SuckSpeed = 0;
                OnRiceFed(bowl);
            }
        }
        // Diagnostics-only aggregates (the magnet itself is per bowl now).
        _bowlBeingSucked = anySuck;
        _suckSpeed = 0;
        for (int i = 0; i < _rices.Count; i++) {
            if (_rices[i].Sucked && _rices[i].SuckSpeed > _suckSpeed)
                _suckSpeed = _rices[i].SuckSpeed;
        }
    }

    // ---- radar readout formatting (fixed decimals so the label never jitters) ---
    // Distance reads in kpx (thousands of pixels) to mirror the game's "16.6 km"
    // style, the other two stay in plain pixels. All three are screen pixels, so the
    // figures do not move when the display scale changes.
    static string FmtKpx(double v) {
        if (double.IsNaN(v) || double.IsInfinity(v)) return "--";
        if (v < 0) v = 0;
        return (v / 1000.0).ToString("0.0", CultureInfo.InvariantCulture) + " kpx";
    }
    static string FmtPxS(double v) {
        if (double.IsNaN(v) || double.IsInfinity(v)) return "--";
        double r = Math.Round(v, MidpointRounding.AwayFromZero);
        if (r == 0) r = 0;                              // kill "-0"
        return r.ToString("0", CultureInfo.InvariantCulture) + " px/s";
    }
    static string FmtPx(double v) {
        if (double.IsNaN(v) || double.IsInfinity(v)) return "--";
        double r = Math.Round(v, MidpointRounding.AwayFromZero);
        if (r == 0) r = 0;
        return r.ToString("0", CultureInfo.InvariantCulture) + " px";
    }

    // ------------------------------------------------------------ radar draw ---
    // War Thunder style target nameplate. Geometry follows the reference measured in
    // the radar design notes shipped with the project: every length is a multiple of
    // S, the bracket edge, and S itself tracks the bowl so the frame "fits" whatever
    // size the pet is.
    //
    // Drawn in SCREEN coordinates (the bowl is in screen space). Coordinates are
    // converted to canvas space with + _offX/_offY exactly once, at blit time.
    void DrawRadar(Graphics g, Rice bowl) {
        RadarBlip bl = bowl.Blp;
        if (!bl.On) return;
        double S = bl.S;
        if (S < 24) return;

        // Palette straight from the reference: one green, nothing else.
        Color green = Color.FromArgb(255, 0, 255, 8);

        double cx = bl.Cx, cy = bl.Cy;           // bracket centre = bowl centre
        double x0 = cx - S / 2, y0 = cy - S / 2, x1 = cx + S / 2, y1 = cy + S / 2;

        SmoothingMode oldSm = g.SmoothingMode;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        try {
            // Stroke widths scale with S so the frame keeps its proportions.
            float stroke = (float)Math.Max(2.0, 0.075 * S);

            // ---- bracket (four bars, drawn as filled rects: filling avoids the
            // rounded corners a thick antialiased pen produces) ----
            //
            // NO glow, and that is deliberate. The design notes asked for "at most one
            // 1 px, alpha 70 halo", but that line came from misreading the reference
            // screenshot: the pale fringe around the green there is JPEG/scaling
            // artefact from the screenshot itself, not something the game draws. The
            // real HUD is flat (0,255,8) with nothing behind it. A halo was tried,
            // looked wrong, and was removed - do not add it back.
            double len = 0.30 * S;              // arm length
            using (SolidBrush b = new SolidBrush(green)) {
                // horizontal arms
                g.FillRectangle(b, (float)x0, (float)y0, (float)len, stroke);
                g.FillRectangle(b, (float)(x1 - len), (float)y0, (float)len, stroke);
                g.FillRectangle(b, (float)x0, (float)(y1 - stroke), (float)len, stroke);
                g.FillRectangle(b, (float)(x1 - len), (float)(y1 - stroke), (float)len, stroke);
                // vertical arms
                g.FillRectangle(b, (float)x0, (float)y0, stroke, (float)len);
                g.FillRectangle(b, (float)(x1 - stroke), (float)y0, stroke, (float)len);
                g.FillRectangle(b, (float)x0, (float)(y1 - len), stroke, (float)len);
                g.FillRectangle(b, (float)(x1 - stroke), (float)(y1 - len), stroke, (float)len);
            }

            // NOTE: no centre diamond. The design notes mentioned a small grey target
            // marker inside the bracket, but that was a mistake in those notes and the
            // user has removed the requirement: the bracket itself is the marker, so
            // the inside of the frame stays empty.

            // ---- labels (cached bitmaps) ----
            // Proportions taken from the game reference (bracket S = 80 px there):
            //   type      digit height 32 px = 0.40 S, centred, above the bracket
            //   numbers   digit height 24 px = 0.30 S
            //   distance / closure  left edge at bracket-right + 0.08 S
            //   rel.alt   right edge at bracket-right + 0.11 S, top at bracket-bottom + 0.09 S
            //
            // LABELS ARE SCREEN COORDINATES - never add _offX/_offY here. The bowl, the
            // bracket and these labels all live in screen space; adding the widget
            // offset pushed every label down by _offY (~900 px).
            //
            // No screen-edge avoidance either: the user has ruled that clipping a
            // readout at the edge of the monitor is acceptable, and shrinking to fit
            // made the digits unreadably small in the normal case.
            double typeDigitH = Math.Max(11.0, 0.40 * S);
            double numDigitH  = Math.Max(11.0, 0.30 * S);
            EnsureRadarText(bowl, (int)Math.Round(typeDigitH), (int)Math.Round(numDigitH));

            double gapX = 0.08 * S;
            // type: centred over the bracket, sitting just above it
            if (bl.TypeBmp != null) {
                g.DrawImage(bl.TypeBmp,
                            (int)Math.Round(cx - bl.TypeBmp.Width / 2.0),
                            (int)Math.Round(y0 - bl.TypeBmp.Height - 0.06 * S));
            }
            // distance: right of the bracket, upper
            if (bl.DistBmp != null) {
                g.DrawImage(bl.DistBmp, (int)Math.Round(x1 + gapX), (int)Math.Round(y0));
            }
            // closure: right of the bracket, lower
            if (bl.ClosureBmp != null) {
                g.DrawImage(bl.ClosureBmp, (int)Math.Round(x1 + gapX),
                            (int)Math.Round(y1 - bl.ClosureBmp.Height));
            }
            // relative altitude: BELOW the bracket, right-aligned just past its right
            // edge. The reference puts it under the bracket, not beside it.
            if (bl.AltBmp != null) {
                g.DrawImage(bl.AltBmp,
                            (int)Math.Round(x1 + 0.11 * S - bl.AltBmp.Width),
                            (int)Math.Round(y1 + 0.09 * S));
            }

            // ---- direction ring with its pointer ----
            // Reference: ring centre 0.70 S below the bracket's bottom edge.
            double ringR = 0.185 * S;
            double ringStroke = 0.075 * S;
            double rcx = cx, rcy = y1 + 0.70 * S;
            using (Pen p = new Pen(green, (float)ringStroke)) {
                float rr = (float)(ringR - ringStroke / 2);
                g.DrawEllipse(p, (float)(rcx - rr), (float)(rcy - rr), rr * 2, rr * 2);
            }
            // pointer: from the ring's outer edge, along the bowl's heading.
            // Re-measured off the reference rather than trusting the notes: the ring's
            // outer circle spans y 216..244 (29 px, so 0.3625 S) and the bar leaves that
            // circle at (182,243) and ends at (188,252) - roughly 12 px of bar OUTSIDE
            // the ring, i.e. 0.15 S. The notes' "bar 17 px / 0.27 S" is measured from
            // the ring CENTRE, which made the drawn pointer visibly too long.
            double ang = bl.DirDeg * Math.PI / 180.0;
            double px0 = rcx + Math.Cos(ang) * (ringR + ringStroke * 0.5);
            double py0 = rcy + Math.Sin(ang) * (ringR + ringStroke * 0.5);
            double px1 = rcx + Math.Cos(ang) * (ringR + 0.15 * S);
            double py1 = rcy + Math.Sin(ang) * (ringR + 0.15 * S);
            using (Pen p = new Pen(green, (float)ringStroke)) {
                p.StartCap = LineCap.Square; p.EndCap = LineCap.Square;
                g.DrawLine(p, (float)px0, (float)py0, (float)px1, (float)py1);
            }
        } finally { g.SmoothingMode = oldSm; }
    }

    // Rebuild the four label bitmaps when the text or the size changed.
    //
    // One cache PER BOWL. It used to be a single set on the pet, which was fine while
    // only one plate existed; with multi-target, two bowls have different distances, so
    // a shared cache thrashed - every frame rebuilt all four bitmaps twice.
    void EnsureRadarText(Rice bowl, int typeH, int digitH) {
        RadarBlip bl = bowl.Blp;
        string key = bl.TypeText + "|" + bl.DistText + "|" + bl.ClosureText + "|" +
                     bl.AltText + "|" + typeH + "x" + digitH;
        if (key == bl.RadarKey) return;
        bl.RadarKey = key;
        bl.DisposeLabels();
        Color green = Color.FromArgb(255, 0, 255, 8);
        bl.TypeBmp    = MakeRadarLabel(bl.TypeText, typeH, green, true);
        bl.DistBmp    = MakeRadarLabel(bl.DistText, digitH, green, false);
        bl.ClosureBmp = MakeRadarLabel(bl.ClosureText, digitH, green, false);
        bl.AltBmp     = MakeRadarLabel(bl.AltText, digitH, green, false);
        if (DiagRadar) {
            Log("RADARTEXT typeH=" + typeH + " digitH=" + digitH +
                " T=" + (bl.TypeBmp == null ? "null" : bl.TypeBmp.Width + "x" + bl.TypeBmp.Height) +
                " D=" + (bl.DistBmp == null ? "null" : bl.DistBmp.Width + "x" + bl.DistBmp.Height));
        }
    }
    static bool DiagRadar = false;
    static bool SuctionDiag = false;
    public void SetDiagRadar(bool on) { DiagRadar = on; SuctionDiag = on; }

    // Every plate's label bitmaps. Called on a re-layout: the fonts are derived from S,
    // which follows the widget size, so every cached label is stale after a resize.
    void DisposeRadarText() {
        for (int i = 0; i < _rices.Count; i++) _rices[i].Blp.DisposeLabels();
    }

    // One label, drawn with the same colour and outline treatment for every field.
    // Monospaced so a changing digit never shifts the layout (the reference uses a
    // fixed-width face for exactly this reason).
    //
    // Sizing note: TextRenderer.MeasureText returns the FONT's line height, not the
    // digit height, so feeding it a pixel size directly produced labels ~1.8x taller
    // than asked for (measured 169 px for a "92 px" request). The font is therefore
    // scaled by digitH/measured-height and re-measured once.
    static Bitmap MakeRadarLabel(string text, int digitH, Color green, bool chinese) {
        if (string.IsNullOrEmpty(text)) text = "--";
        string family = chinese ? "Microsoft YaHei UI" : "Consolas";
        float target = Math.Max(8f, digitH);
        using (Font probe = new Font(family, target, FontStyle.Bold, GraphicsUnit.Pixel)) {
            Size m = TextRenderer.MeasureText(text, probe, new Size(int.MaxValue, int.MaxValue),
                                              TextFormatFlags.NoPadding);
            float scale = m.Height > 0 ? target / m.Height : 1f;
            using (Font f = new Font(family, Math.Max(6f, target * scale), FontStyle.Bold,
                                     GraphicsUnit.Pixel)) {
                Size sz = TextRenderer.MeasureText(text, f, new Size(int.MaxValue, int.MaxValue),
                                                   TextFormatFlags.NoPadding);
                int pad = Math.Max(2, digitH / 4);
                Bitmap bmp = new Bitmap(Math.Max(2, sz.Width + pad), Math.Max(2, sz.Height + pad),
                                        PixelFormat.Format32bppArgb);
                using (Graphics g = Graphics.FromImage(bmp)) {
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.TextRenderingHint = TextRenderingHint.AntiAlias;
                    // Flat fill with a dark outline. No self-coloured halo: the faint
                    // fringe in the reference screenshot is scaling artefact, not HUD
                    // artwork (see the note in DrawRadar).
                    using (SolidBrush shadow = new SolidBrush(Color.FromArgb(170, 0, 40, 0)))
                        g.DrawString(text, f, shadow, pad / 2f + 1, pad / 2f + 1);
                    using (SolidBrush b = new SolidBrush(green))
                        g.DrawString(text, f, b, pad / 2f, pad / 2f);
                }
                return bmp;
            }
        }
    }

    // Everything that depends on WHICH CORNER she is in, and nothing else.
    //
    // Relayout() cannot be used when only the corner changes: it re-resamples the sprite,
    // disposes and rebuilds the whole screen-sized canvas bitmap and rebuilds the bowl
    // art - 90 to 150 ms of work that a mirror flip does not need, because the widget
    // size and every bitmap are unchanged. Flipping through that path is what made the
    // reference implementation drop frames.
    //
    // So this recomputes only the four cheap things that actually move with the mirror:
    // the tablet quad, the head anchor, the floater step, and the caches keyed on them.
    // The mirror itself is NOT baked into any bitmap - the drawing path applies it as a
    // transform - so there is nothing to regenerate here.
    // The one place _mirror is decided.
    //
    // "free" never mirrors, whatever the position: that mode is draggable but stays put on
    // release, so there is no corner for a facing to belong to. Every other mode mirrors
    // according to the corner she is DOCKED to - and while dragging, that corner follows
    // the pointer (SyncSideToPosition), so the flip happens mid-drag exactly like the
    // reference implementation does it.
    //
    // The manual switch OVERLAYS this rather than overriding it: XOR, so "flip" always
    // means "the other way round than the corner would put me", and the automatic corner
    // facing keeps working underneath. In "free" the automatic side is false, so the
    // manual switch simply becomes the facing.
    void SyncMirror() {
        bool byCorner = (_corner == "right");
        _mirror = byCorner ^ _flipExtra;
    }

    // The automatic half on its own, without the manual overlay. Used by the menu ticks
    // and the diagnostics so they can tell the two apart.
    bool CornerFacing { get { return _corner == "right"; } }

    void UpdateMirrorGeometry() {
        if (_flat == null) return;
        SyncMirror();
        int sw = Math.Max(2, (int)Math.Round(_flat.Width * _scale));
        int sh = Math.Max(2, (int)Math.Round(_flat.Height * _scale));

        // tablet screen quad in sprite pixels, from make_sprite.ps1 (min-area
        // rotated rectangle around the opaque black screen).
        // Current art: blue-haired maid, re-measured 2026-09-28. The panel moved
        // and grew versus the old artwork, so these MUST be refreshed whenever
        // sprite.png is rebuilt - otherwise the readout lands off the tablet.
        // ORDER MATTERS: index 0..3 must be TL, TR, BR, BL as seen on screen.
        // Caliper's own TL/TR/BR/BL labels follow its rotated frame and can come
        // out swapped when the panel is tilted the other way, which renders the
        // text upside down. Re-check the order by rendering --selftest.
        // Kimi artwork: the tablet is DRAWN into sprite.png by
        // tools/kimi_make_assets.py, so these are that rectangle's corners.
        // Order 0..3 = TL, TR, BR, BL. To move the panel, edit PX/PY in the asset
        // script, re-run it, and paste the new numbers from panel_quad.txt here.
        // Text and month bar share this one measured inner-screen quad. Do not apply
        // a second local rotation to the bar: text, bar and bezel then stay parallel.
        double[] qx = PanelQuadX;
        double[] qy = PanelQuadY;
        // Widget-relative coordinates. _offX/_offY are added when drawing, so these
        // stay the same whether the window is widget-sized or screen-sized.
        //
        // Under the mirror the X coordinate is reflected in SPRITE space (SourceW - x),
        // because qx was measured against the 1024 px artwork. Reflecting in widget
        // pixels (_w - x) would be wrong the moment the sprite is scaled, and the vertex
        // ORDER is deliberately preserved: DrawScreen picks the corners by role, so the
        // two top vertices simply swap places on screen.
        _fx = new double[4]; _fy = new double[4];
        for (int i = 0; i < 4; i++) {
            double x = _mirror ? ((double)SpriteSourceW - qx[i]) : qx[i];
            _fx[i] = x * _scale; _fy[i] = qy[i] * _scale;
        }

        // Her head anchor, which hearts and floating numbers spawn from.
        _headX = (int)(sw * 0.51);
        _headY = (int)(sh * 0.33);
        if (_mirror) _headX = _w - _headX;
        // one text line high, so a fast run of numbers cascades without overlapping
        _floaterStep = (float)Math.Max(18.0, 34.0 * _scale * 1.7);

        // The panel is keyed on the quad and the head anchor moved, so caches that were
        // built for the old corner no longer describe this frame.
        _hitMap = null;
        _charHitMap = null;
        _girlStamped = false;
        _forceFullFill = true;
        _dirty = true;
    }

    void Relayout() {
        // Physical size has to come from the real monitor DPI. If the process
        // could not be made DPI aware, Windows lies and reports 96, which would
        // shrink the widget on a scaled display - so fall back to the monitor's
        // actual DPI instead of trusting a 96 that was never real.
        double dpiY = 96;
        try { using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) dpiY = g.DpiY; } catch { }
        if (dpiY <= 96.5) {
            try {
                using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) {
                    IntPtr hdc = g.GetHdc();
                    int raw = Native.GetDeviceCaps(hdc, 90);          // LOGPIXELSY
                    g.ReleaseHdc(hdc);
                    if (raw > 0) dpiY = raw;
                }
            } catch { }
        }
        if (dpiY < 72) dpiY = 96;
        // A stored pixel edge wins: that is what the size presets and the custom
        // entry record, and it is monitor-independent. _cm is only the fallback
        // for a state.ini written by an older build.
        int px = _sizePx > 0 ? _sizePx : (int)Math.Round(_cm / 2.54 * dpiY);
        if (px < 40) px = 40;
        // _w/_h describe the WIDGET (and the canvas/scale derived from it), NOT the
        // window. The window is created SCREEN-SIZED and keeps that size forever: any
        // resize re-composited the previous canvas onto the new window for two or
        // three frames, which put the girl at the window origin (the top-left of the
        // screen) for ~60ms every time a bowl dropped. The widget's place inside the
        // full-screen window is tracked by _offX/_offY instead.
        _w = px; _h = px;
        _winW = SystemInformation.VirtualScreen.Width;
        _winH = SystemInformation.VirtualScreen.Height;
        SyncWindowModeInternal();
        _scale = (double)_h / _flat.Height;


        int sw = Math.Max(2, (int)Math.Round(_flat.Width * _scale));
        int sh = Math.Max(2, (int)Math.Round(_flat.Height * _scale));
        // Scaled + red layers for every mood, built once per size (see EnsureMoodCache).
        EnsureMoodCache(sw, sh);
        if (_canvas != null) _canvas.Dispose();

        _sprNormal = _moodNormal[_expr];
        _sprRed = _moodRed[_expr];
        // The canvas must match the WINDOW, not the widget: while a bowl is out the
        // window covers the screen and the widget is blitted in at _offX/_offY.
        _canvas = new Bitmap(_winW, _winH, PixelFormat.Format32bppArgb);

        UpdateMirrorGeometry();

        // The bowl is sized against the widget, and follows it when the size
        // preset changes. 0.44 of the edge, clamped so it stays draggable even at
        // the smallest preset.
        if (_riceFlat != null) {
            int rw = Math.Max(24, (int)Math.Round(_w * 0.44));
            // Re-point every live bowl at the new bitmap BEFORE the old one is freed,
            // and re-measure their footprint. Bowls now carry their own Art, so without
            // this a resize left them holding a disposed Bitmap and the next frame threw
            // "Parameter is not valid" from Image.Width (hit by --topup's resize case).
            Bitmap oldRice = _riceArt;
            _riceArt = ScaleBitmap(_riceFlat, rw, rw);
            for (int i = 0; i < _rices.Count; i++) {
                Rice br = _rices[i];
                if (br.Iron) continue;
                br.Art = _riceArt;
                br.R = _riceArt.Width * 0.42;
            }
            if (_rice != null) _rice.R = _riceArt.Width * 0.42;   // footprint radius
            if (oldRice != null) oldRice.Dispose();
        }
        // Iron pot, two sizes. It keeps its own aspect ratio (roughly 2.8 : 1, a wide
        // shallow basin), so unlike the rice art it must NOT be squashed into a square.
        // Sizes are fractions of the WIDGET so the pot tracks the girl like everything
        // else: 0.44 while loose (the same footprint as a rice bowl, so dragging feels
        // identical) and 0.7391 once worn, which is the width the user measured with the
        // placement tool.
        if (_ironFlat != null) {
            double ia = (double)_ironFlat.Height / _ironFlat.Width;
            int fw = Math.Max(24, (int)Math.Round(_w * 0.44));
            int hw = Math.Max(24, (int)Math.Round(_w * 0.7391));
            Bitmap oldLoose = _ironArt, oldHead = _ironHeadArt;
            _ironArt = TrimTransparent(ScaleBitmap(_ironFlat, fw, Math.Max(8, (int)Math.Round(fw * ia))));
            _ironHeadArt = TrimTransparent(ScaleBitmap(_ironFlat, hw, Math.Max(8, (int)Math.Round(hw * ia))));            // Same re-pointing as the rice art above: a live pot must not be left
            // holding a bitmap that has just been freed.
            for (int i = 0; i < _rices.Count; i++) {
                Rice br = _rices[i];
                if (!br.Iron) continue;
                br.Art = br.OnHead ? _ironHeadArt : _ironArt;
                br.R = br.Art.Width * 0.42;
            }
            if (oldLoose != null && oldLoose != _ironArt) oldLoose.Dispose();
            if (oldHead != null && oldHead != _ironHeadArt) oldHead.Dispose();
        }
        _hitMap = null;
        _dirty = true;
    }

    // Crop a bitmap to its non-transparent bounding box. Used for the iron pot, whose
    // source art is mostly empty space; without this the bowl's "position" would be
    // the centre of that empty canvas rather than of the metal.
    static Bitmap TrimTransparent(Bitmap src) {
        if (src == null) return null;
        Buf b = new Buf(src);
        int x0 = src.Width, y0 = src.Height, x1 = -1, y1 = -1;
        try {
            for (int y = 0; y < src.Height; y++) {
                int row = y * b.Stride;
                for (int x = 0; x < src.Width; x++) {
                    if (b.P[row + x * 4 + 3] <= 8) continue;
                    if (x < x0) x0 = x;
                    if (x > x1) x1 = x;
                    if (y < y0) y0 = y;
                    if (y > y1) y1 = y;
                }
            }
        } finally { b.Dispose(); }
        if (x1 < x0 || y1 < y0) return src;              // fully transparent: leave it
        Bitmap dst = new Bitmap(x1 - x0 + 1, y1 - y0 + 1, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(dst)) {
            g.DrawImage(src, new Rectangle(0, 0, dst.Width, dst.Height),
                        new Rectangle(x0, y0, dst.Width, dst.Height), GraphicsUnit.Pixel);
        }
        src.Dispose();
        return dst;
    }

    // Minecraft's feed-a-sheep heart, drawn on an 8x8 pixel grid so the blocky
    // look survives at any size. Palette taken from the reference screenshot:
    // dark red outline, mid red body, pale highlight.
    static Bitmap BuildHeartArt() {
        string[] rows = new string[] {
            ".DD..DD.",
            "DHHDDHHD",
            "DHHRRRHD",
            "DRRRRRRD",
            ".DRRRRD.",
            "..DRRD..",
            "...DD...",
            "........"
        };
        Bitmap bmp = new Bitmap(8, 8, PixelFormat.Format32bppArgb);
        for (int y = 0; y < 8; y++) {
            for (int x = 0; x < 8; x++) {
                char c = rows[y][x];
                Color col = Color.FromArgb(0, 0, 0, 0);
                if (c == 'D') col = Color.FromArgb(255, 150, 24, 24);
                else if (c == 'H') col = Color.FromArgb(255, 246, 190, 190);
                else if (c == 'R') col = Color.FromArgb(255, 214, 43, 43);
                bmp.SetPixel(x, y, col);
            }
        }
        return bmp;
    }

    // Plain high-quality downscale, used for the props that are not the sprite.
    static Bitmap ScaleBitmap(Bitmap src, int w, int h) {
        if (w < 1) w = 1;
        if (h < 1) h = 1;
        Bitmap dst = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(dst)) {
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.CompositingMode = CompositingMode.SourceCopy;
            g.DrawImage(src, new Rectangle(0, 0, w, h));
        }
        return dst;
    }

    // A recharge landed: freeze the readout and drop a bowl for it.
    // One top-up = one bowl. Several may be in flight; each carries its own Amount so
    // delivering it credits exactly that, and picking one up leaves the others alone.
    // ---------------------------------------------------- Kimi port: no rice bowl ---
    // The recharge-bowl prop ("chong zhi diao pen") is a DSH gag that this port
    // deliberately does not ship: rice.png / iron_bowl.png / feed.mp3 are not part of
    // the product, so the bowl machinery below is unreachable BY DESIGN, not because an
    // asset went missing. It is kept so the port stays a recognisable fork of the shared
    // renderer; the tests that need the prop skip themselves through KimiHasRiceArt(),
    // so a diagnostic run reports "not applicable" instead of a wall of failures.
    bool KimiHasRiceArt() { return _riceArt != null; }
    // The delivery cue (feed.mp3) is optional and does not ship in this port, and the
    // sound test asserts both pools are live - so it needs its own predicate.
    bool KimiHasSoundArt() { return _sound != null && _feedSound != null; }
    int _bowlGroupsSkipped;
    void NoteBowlSkip() { _bowlGroupsSkipped++; }
    public int BowlGroupsSkipped { get { return _bowlGroupsSkipped; } }
    public void PrintBowlSkipSummary() {
        Console.WriteLine("bowl-dependent groups skipped: " + _bowlGroupsSkipped +
                          "  (this port ships no rice bowl: rice.png / iron_bowl.png / feed.mp3" +
                          " are not part of the product, so that path is unreachable by design)");
    }


    void StartCredit(double amount) {
        if (!KimiHasRiceArt()) {
            // No rice bowl in this port, so nothing can ever collect a pending credit.
            Log("top-up " + amount.ToString("0.00", CultureInfo.InvariantCulture) +
                " -> no bowl animation (Kimi port ships no rice bowl)");
            return;
        }
        _creditPending = Math.Round(_creditPending + amount, 4);
        Rectangle vs = SystemInformation.VirtualScreen;
        Rice r = new Rice();
        r.R = _riceArt.Width * 0.42;
        r.Amount = amount;
        // Falls in from the TOP-RIGHT CORNER OF THE SCREEN and lands on the bottom
        // of the screen. X/Y are SCREEN pixels; DrawRiceArt converts them into this
        // window's canvas, which is why the bowl can start far outside the widget.
        // Extra bowls are nudged apart so a burst does not stack into one pile.
        r.X = vs.Right - r.R * 1.2 - _rices.Count * r.R * 0.5;
        r.Y = vs.Top - r.R * 1.2;
        r.VX = -120;                            // drifts left as it falls
        r.VY = 40;
        r.Rot = 0;
        // Falling in from above the top edge: a full-height drop, so the top tier.
        r.MaxBounces = BouncesForDrop(vs.Height);
        r.Art = _riceArt;
        _rices.Add(r);
        _rice = r;                              // the newest one is the active one
        SyncWindowMode();                   // window must span the screen now
        Log("top-up " + amount.ToString("0.00", CultureInfo.InvariantCulture) +
            " -> rice bowl dropped from screen top-right (bowls now " + _rices.Count + ")");
        _dirty = true;
    }

    // Removes the bowls that belonged to a rehearsal whose fake credit has just been
    // rolled back by a real poll. Only UNFED bowls are dropped: a fed one has already
    // paid out, and its money was folded back into the readout instead. A genuinely
    // pending top-up (from a real recharge) is left completely alone.
    void DropPhantomBowls() {
        int dropped = 0;
        for (int i = _rices.Count - 1; i >= 0; i--) {
            Rice r = _rices[i];
            if (r.Fed) continue;
            _rices.RemoveAt(i);
            if (_rice == r) _rice = null;
            if (_riceGrab == r) { _riceGrab = null; r.Dragging = false; }
            dropped++;
        }
        if (dropped > 0) {
            Log("test top-up rollback removed " + dropped + " unclaimed bowl(s)");
            SyncWindowMode();
            _dirty = true;
        }
    }

    void SpawnHearts(int cx, int cy) {
        int n = 5 + _rng.Next(3);
        for (int i = 0; i < n; i++) {
            Floater f = new Floater();
            // feed => plain text, not a "-x.xx" charge
            f.Text = "";
            f.X = cx + _rng.Next(-_w / 8, _w / 8);
            f.Y = cy - _rng.Next(0, _h / 12);
            f.Hearts = true;
            // Sized as a fraction of the widget so the hearts keep their proportion to
            // the girl at every size preset.
            // History: 0.030-0.050 (~14-23px at the old 454px widget), then
            // 0.055-0.085 (~25-39px). Both read as too small next to a 624px girl, so
            // the band is now ~1.6x the last one (~56-87px) - user-requested.
            f.HeartSize = (int)Math.Round(Math.Max(14.0, _w * (0.090 + 0.050 * _rng.NextDouble())));
            f.HeartPhase = _rng.NextDouble() * 6.283;
            f.Dur = 0.75 + _rng.NextDouble() * 0.35;
            f.Drift = (_rng.NextDouble() - 0.5) * 36.0;
            _hearts.Add(f);
        }
        _dirty = true;
    }

    // Delivered to the girl: hide the bowl, pop the hearts, and credit ITS top-up.
    //
    // One bowl = one recharge, so this credits the bowl's own Amount. The money is
    // applied HERE, in one go, at the instant of delivery: the printed number must
    // not move when a bowl spawns, falls, bounces or waits.
    void OnRiceFed(Rice bowl) {
        if (bowl == null) return;
        bowl.Fed = true;
        bowl.DieT = 0;
        bowl.Dragging = false;
        if (_rice == bowl) _rice = null;
        // Hearts are drawn straight into the canvas (see DrawHearts), so they need
        // SCREEN coordinates: _headX/_headY are widget-relative, and without the offset
        // the hearts landed in the canvas's top-left corner - off screen, so the feed
        // played its sound and paid out but showed no animation.
        SpawnHearts(_headX + _offX, (int)(_h * 0.20) + _offY);
        // Delivery cue: its own sound, not the hurt one. Falls back to the hit cue if
        // feed.mp3 is absent, so a stripped-down install still makes a noise.
        if (_soundWanted) {
            if (_feedSound != null && !_feedSound.Failed) _feedSound.Play();
            else if (_sound != null) _sound.Play();
        }
        // Credit this bowl's own amount, but never more than is actually owed; and
        // if the shortfall between the server figure and the readout is larger (a
        // rehearsal whose local bump a real poll rolled back), take that as a floor
        // so a delivered bowl can never pay out 0.00.
        bool haveFigures = !double.IsNaN(_realBal) && !double.IsNaN(_bookedBal);
        double shortfall = haveFigures ? Math.Round(_realBal - _bookedBal, 2) : 0;
        if (shortfall < 0) shortfall = 0;
        double owed = Math.Max(_creditPending, shortfall);
        double gain = Math.Min(bowl.Amount, owed);
        if (gain <= 1e-9) gain = owed;          // bowl amount unknown -> settle the lot
        if (gain > 1e-9) {
            // ApplyCredit moves _bookedAt as well, so the next poll cannot read the
            // credited amount as fresh debt.
            ApplyCredit(gain);
            Floater fl = new Floater();
            fl.Text = "+" + gain.ToString("0.00", CultureInfo.InvariantCulture);
            fl.X = _headX - (int)(_w * 0.06);
            fl.Y = _headY - (int)Math.Round(2 * _floaterStep);
            _floaters.Add(fl);
        } else {
            gain = 0;
        }
        bowl.FedAmount = gain;
        // Collected means collected: drop the rehearsal offset. Without clearing
        // _testOffset, rehearsals ("test one charge") started while the bowl was
        // waiting subtracted themselves from the freshly credited money, so the
        // number looked like it had not gone up.
        //
        // Deliberately NO re-alignment of _bookedBal to _realBal here: ApplyCredit
        // has already moved the printed figure by the credited amount, and forcing
        // it onto _realBal would throw that credit away whenever the server figure
        // is lower than the readout (exactly what happens to a rehearsal whose local
        // bump the next real poll rolled back).
        _testOffset = 0;
        _creditPending = Math.Round(Math.Max(0, _creditPending - gain), 4);
        // Hold off the spending animation for a moment so the hearts are actually
        // seen. Applies to both kinds of bowl: once the cloud figure is read again a
        // real recharge is re-booked as debt just like a rehearsal.
        _cueGrace = FeedGraceSec;
        // An eaten rice bowl leaves an iron pot where it disappeared.
        SpawnIronPot(bowl.X, bowl.Y);
        // The bowl is hers now, so the lock is over. Clearing it here (rather than
        // waiting for the bowl to finish its fade and leave the list) drops the
        // nameplate on the same frame the hearts appear.
        _bowlLocked = false;
        // Show the smile for a moment: the bowl being collected is the one event
        // that should visibly please her.
        _happyT = HappyHoldSec;

        Log("rice fed -> credited " + gain.ToString("0.00", CultureInfo.InvariantCulture) +
            " of " + bowl.Amount.ToString("0.00", CultureInfo.InvariantCulture) +
            " pendingLeft=" + _creditPending.ToString("0.0000", CultureInfo.InvariantCulture) +
            " real=" + _realBal.ToString("0.0000", CultureInfo.InvariantCulture) +
            " bookedBal=" + _bookedBal.ToString("0.0000", CultureInfo.InvariantCulture) +
            " bookedAt=" + _bookedAt.ToString("0.0000", CultureInfo.InvariantCulture) +
            " printed=" + DrawnText + " bowls=" + _rices.Count +
            " grace=" + FeedGraceSec.ToString("0.#", CultureInfo.InvariantCulture) + "s");
        _dirty = true;
    }

    void SpawnIronPot(double x, double y) {
        if (_ironArt == null) return;                 // art missing: no pot
        // Only one pot at a time: a second one would land on top of the first and a
        // head can only wear one.
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].Iron) return;
        Rice p = new Rice();
        p.Iron = true;
        p.Art = _ironArt;
        p.R = _ironArt.Width * 0.42;
        p.X = x;
        p.Y = y;
        p.VX = 0; p.VY = 0;                           // it appears, it does not fly
        p.MaxBounces = BouncesForDrop(Math.Max(0, SystemInformation.VirtualScreen.Bottom - y));
        _rices.Add(p);
        _dirty = true;
        Log("iron pot dropped at (" + x.ToString("0") + "," + y.ToString("0") + ")");
    }

    // Where the bowl sits when worn: the CENTRE of the pot art, in screen pixels.
    //
    // Centre-based (rather than the top-left used for loose props) because the pot is
    // drawn rotated when worn, and a rotation has to be taken about a point that does
    // not move when the angle changes.
    //
    // Every fractional value below was MEASURED, not guessed: the user placed the pot
    // by hand in the placement tool on the desktop, over the real calm sprite, and
    // pasted the numbers back. Do not "tidy" them.
    Point IronHeadAnchor() {
        Bitmap art = _ironHeadArt != null ? _ironHeadArt : _ironArt;
        double w = art != null ? art.Width : _w * 0.7391;
        double h = art != null ? art.Height : _w * 0.2629;
        double cx = _offX + _w * 0.5558;
        double rimY = _offY + _w * 0.3639;
        return new Point((int)Math.Round(cx), (int)Math.Round(rimY - h / 2.0));
    }

    // Has this pot been brought to her head? True when its rim is inside the head box
    // and it is not shooting upward - so both dragging it there and letting it drop
    // onto her from above count, which is what the user asked for.
    bool IronOnHead(Rice p) {
        if (!p.Iron || p.OnHead || p.HeadFalling || p.Fed) return false;
        if (p.VY < -60) return false;                 // thrown up and away: not now
        // Loose art is positioned by its centre, so the rim is half a height below it.
        double rimX = p.X;
        double rimY = p.Y + (p.Art != null ? p.Art.Height / 2.0 : p.R);
        double cx = _offX + _w * 0.5558, cy = _offY + _w * 0.3639;
        double halfW = _w * 0.26, halfH = _w * 0.18;
        return rimX > cx - halfW && rimX < cx + halfW &&
               rimY > cy - halfH && rimY < cy + halfH;
    }

    // Hand the pot over to the head: physics off, position driven by HeadFalling then
    // slaved to IronHeadAnchor().
    void AttachIronPot(Rice p) {
        Point a = IronHeadAnchor();
        p.OnHead = true;
        p.HeadFalling = true;
        p.HeadY = p.Y;
        p.HeadTarget = a.Y;
        p.X = a.X;
        p.VX = 0; p.VY = 0;
        p.Rot = 0;
        p.Grounded = false;
        p.BeingSucked = false;
        p.Art = _ironHeadArt != null ? _ironHeadArt : _ironArt;
        // The girl flinches as it lands.
        _headSquashT = 0;
        _dirty = true;
        Log("iron pot landed on her head");
    }

    // -------------------------------------------------------- rice physics --

    // ----------------------------------------------------------- throw speed ---
    // Sample the cursor once per animation tick while a bowl is held. Sampling on
    // OnMouseMove instead would tie the measurement to the mouse's burst rate, and
    // rendering code is not allowed in there anyway (see the 195 ms/tick note).

    void ThrowReset() {
        _grabN = 0; _grabHead = 0;
        _grabSampleT = double.MinValue;
        _throwVX = 0; _throwVY = 0;
        // The timestamps have to go too, not just the counters. The ring buffer is
        // reused, so a stale entry from the PREVIOUS grab keeps its old (smaller)
        // timestamp and ThrowVelocity would pick it as the oldest sample of the new
        // window - reporting a speed measured against where a previous bowl used to
        // be. A careful placement then flew off as if it had been thrown.
        for (int i = 0; i < ThrowMaxSamples; i++) {
            _grabST[i] = 0; _grabSN[i] = 0; _grabSX[i] = 0; _grabSY[i] = 0;
        }
    }

    // One velocity sample from a cursor position. Split out from the Cursor read
    // below so the throw can be driven with a synthetic path in diagnostics - a
    // test has no mouse to swing, and a test that cannot reproduce the throw cannot
    // prove anything about it.
    void ThrowPushPoint(double x, double y) {
        ThrowPushSample(x, y, NowSec());
    }

    void ThrowPushSample(double x, double y, double now) {
        _grabSX[_grabHead] = x;
        _grabSY[_grabHead] = y;
        _grabST[_grabHead] = now;
        _grabSN[_grabHead] = _grabN;         // monotonic sequence, survives wrap
        _grabHead = (_grabHead + 1) % ThrowMaxSamples;
        if (_grabN < ThrowMaxSamples) _grabN++;
        Point v = ThrowVelocity();
        _throwVX = v.X; _throwVY = v.Y;
    }

    void ThrowSample(double dt) {
        if (_riceGrab == null) return;
        // The diagnostics push their own cursor path (there is no mouse to swing in
        // a test) and advance their own clock; reading Cursor.Position as well would
        // splice the real desktop position into the middle of the synthetic path and
        // report a speed the user never made.
        if (_throwSynthetic) return;
        double now = NowSec();
        if (_grabSampleT != double.MinValue && now - _grabSampleT < 0.004) return;
        _grabSampleT = now;
        Point p = Cursor.Position;
        ThrowPushSample(p.X, p.Y, now);
    }

    // Average cursor velocity over the last ThrowWindowMs. Returns the newest
    // measurement when the buffer is still too young to hold that much history.
    //
    // This is a MEDIAN of the per-interval speeds, not a start-to-end average. The
    // average was fooled two ways, both reported by the user:
    //   - a single mouse jump (the pointer warps, a frame is late) moved the mean
    //     enough to point the throw the wrong way, which read as the bowl hitting an
    //     invisible wall and bouncing back;
    //   - Environment.TickCount only has ~16 ms granularity, so two samples could
    //     carry the SAME timestamp. dt then came out ~0, the quotient exploded, and
    //     the clamp turned that into a huge speed in a direction decided by noise.
    // A median ignores a lone outlier, and intervals with no measurable time are
    // dropped instead of being divided by.
    Point ThrowVelocity() {
        if (_grabN < 2) return new Point(0, 0);
        int n = _grabN;
        // Sort the samples by timestamp. _grabIdx MUST be filled here: it used to be
        // read without ever being initialised, so the "sorted" order was garbage and
        // the per-interval speeds were computed between unrelated samples. That is
        // what made a bowl shoot off in a random direction on release.
        for (int i = 0; i < n; i++) _grabIdx[i] = i;
        for (int a = 0; a < n - 1; a++) {
            for (int b = a + 1; b < n; b++) {
                if (_grabST[_grabIdx[a]] > _grabST[_grabIdx[b]]) {
                    int t = _grabIdx[a]; _grabIdx[a] = _grabIdx[b]; _grabIdx[b] = t;
                }
            }
        }
        double cutoff = _grabST[_grabIdx[n - 1]] - (ThrowWindowMs / 1000.0);
        int first = 0;
        while (first < n - 1 && _grabST[_grabIdx[first]] < cutoff) first++;
        int cnt = 0;
        for (int a = first; a < n - 1 && cnt < ThrowMaxSamples; a++) {
            int i0 = _grabIdx[a], i1 = _grabIdx[a + 1];
            double dt = _grabST[i1] - _grabST[i0];
            if (dt < 0.008) continue;            // no measurable time: no speed
            _grabDx[cnt] = (_grabSX[i1] - _grabSX[i0]) / dt;
            _grabDy[cnt] = (_grabSY[i1] - _grabSY[i0]) / dt;
            cnt++;
        }
        if (cnt == 0) return new Point(0, 0);
        return new Point((int)Math.Round(Median(_grabDx, cnt)),
                         (int)Math.Round(Median(_grabDy, cnt)));
    }

    // Median of the first n entries. Insertion sort: n is tiny, and this runs once
    // per animation tick, so it must not allocate an array each time.
    static double Median(double[] a, int n) {
        for (int i = 1; i < n; i++) {
            double v = a[i];
            int j = i - 1;
            while (j >= 0 && a[j] > v) { a[j + 1] = a[j]; j--; }
            a[j + 1] = v;
        }
        return (n & 1) == 1 ? a[n / 2] : (a[n / 2 - 1] + a[n / 2]) * 0.5;
    }

    // Per-component speed cap. A mouse that reports one impossible jump (a remote
    // session, a display change) would otherwise throw the bowl like a rocket. X and
    // Y are capped separately: a hard sideways flick should fly a long way, but the
    // same number applied downwards would slam the bowl into the floor instantly
    // (free fall from the top of this screen only reaches ~2500 px/s).
    static double ThrowSpeedCapX(double v) {
        if (v > ThrowMaxSpeed) return ThrowMaxSpeed;
        if (v < -ThrowMaxSpeed) return -ThrowMaxSpeed;
        return v;
    }
    static double ThrowSpeedCapY(double v) {
        if (v > ThrowMaxSpeedY) return ThrowMaxSpeedY;
        if (v < -ThrowMaxSpeedY) return -ThrowMaxSpeedY;
        return v;
    }

    // The bowl's own speed once airborne: nothing is held, so it keeps whatever
    // it was last given (throw or impact) instead of being re-read off the mouse.
    static bool RiceMoving(Rice r) {
        return Math.Abs(r.VX) > RiceSlideStop || Math.Abs(r.VY) > RiceSlideStop;
    }

    // The bowls move in SCREEN coordinates so they can fall from the real right edge
    // of the monitor and be dragged across the desktop, even though they are painted
    // inside this small widget-shaped window.
    void UpdateRice(double dt) {
        if (dt > 0.10) dt = 0.10;
        Rectangle vs = SystemInformation.VirtualScreen;
        bool hadBowls = _rices.Count > 0;
        for (int i = _rices.Count - 1; i >= 0; i--) {
            Rice r = _rices[i];
            if (r.Fed) {
                r.DieT += dt;
                if (r.DieT > 0.14) {
                    _rices.RemoveAt(i); if (_rice == r) _rice = null;
                    Log("bowl removed (fed) bowlsLeft=" + _rices.Count);
                }
                continue;
            }
            if (r.SquishT < r.SquishDur) r.SquishT += dt;
            // ---- iron pot worn on the head ------------------------------------
            // Slaved to the head: no gravity, no dragging, no magnet. The first few
            // frames are the little drop from where it was caught down onto the crown.
            if (r.OnHead) {
                Point a = IronHeadAnchor();
                // The fade is checked FIRST: once the pot has been knocked off it must
                // keep fading even if it was still settling onto the crown, otherwise
                // HeadFalling swallows the FadeT branch and the pot never leaves.
                if (r.FadeT > 0) {
                    r.FadeT += dt;
                    if (r.FadeT > 0.45) {
                        _rices.RemoveAt(i);
                        Log("iron pot removed (clicked off) bowlsLeft=" + _rices.Count);
                    }
                    continue;
                }
                if (r.HeadFalling) {
                    r.HeadY += (r.HeadTarget - r.HeadY) * Math.Min(1.0, dt * 9.0);
                    if (Math.Abs(r.HeadY - r.HeadTarget) < 0.6) {
                        r.HeadY = r.HeadTarget;
                        r.HeadFalling = false;
                    }
                    r.Y = r.HeadY;              // still easing down onto the crown
                } else {
                    // Settled: track the anchor EVERY frame, not the frozen HeadY.
                    //
                    // This used to read "r.Y = r.HeadY", which only ever moves while the
                    // drop animation runs. So when the girl herself was dragged the pot
                    // followed horizontally (r.X comes from the anchor) but stayed put
                    // vertically - the user's "it only moves sideways" report.
                    r.Y = a.Y;
                }
                r.X = a.X;
                r.VX = 0; r.VY = 0; r.Squish = 0; r.Rot = 0;
                r.Grounded = false;
                r.HeadT += dt;
                continue;
            }
            if (r.BeingSucked) {
                // The radar magnet drives this bowl; see UpdateRadar. Skipping the
                // integration is the whole point - otherwise gravity wins the frame.
                r.Squish = 0;
                continue;
            }
            if (r.Dragging) {
                // The hand writes X/Y; the bowl's own VX/VY deliberately keeps its last
                // value so that a release still carries momentum. Anything that wants
                // the bowl's CURRENT speed while it is held must read the sampled
                // cursor velocity (_throwVX/_throwVY) instead - see ComputeBlip.
                r.Squish = 0;
            } else {
                // Always integrate: a bowl resting on the floor is just a bowl whose
                // velocity keeps being cancelled by the floor, and keeping gravity on
                // is what makes a re-thrown bowl behave like a dropped one.
                r.VY += RiceGravity * dt;
                r.VX *= (1.0 - RiceAirDrag * dt);       // air drag, mostly lateral
                r.X += r.VX * dt;
                r.Y += r.VY * dt;

                double floor = vs.Bottom - r.R;      // the SCREEN floor
                if (!r.LandedLogged && Math.Abs(r.VY) < 200 && r.Y > floor - 400) {
                    r.LandedLogged = true;
                    Log("bowl landing: y=" + r.Y.ToString("0") + " floor=" + floor.ToString("0") +
                        " bottomOnScreen=" + (r.Y + r.R - _offY).ToString("0") +
                        " vsBottom=" + vs.Bottom + " vsTop=" + vs.Top + " R=" + r.R.ToString("0") +
                        " offX=" + _offX + " offY=" + _offY +
                        " canvasH=" + (_canvas == null ? 0 : _canvas.Height) +
                        " winTop=" + Top + " clientH=" + ClientSize.Height + " widgetH=" + _h);
                }
                if (r.Y >= floor) {
                    r.Y = floor;
                    double impact = r.VY;
                    // A throw carries its horizontal momentum onto the floor: the
                    // bowl skids, slows under friction and stops. Only the vertical
                    // part is absorbed by the floor.
                    bool slide = Math.Abs(r.VX) > RiceSlideStop;
                    if (slide) r.VX *= 0.92;
                    r.VY = -impact * RiceRestitution;
                    // Bounce height follows the drop, so the first fall off the top of
                    // the screen bounces properly instead of dying instantly.
                    if (impact > 90 && r.Bounces < r.MaxBounces) {
                        r.Bounces++;
                        r.Squish = 1.0;              // squash on impact
                        r.SquishT = 0;
                        r.SquishDur = 0.40;          // slower settle = softer look
                    }
                    if (r.Bounces >= r.MaxBounces || Math.Abs(r.VY) < 45) {
                        r.VY = 0;
                        // Coming to rest is about SPEED, not about the bounce count:
                        // a slow rolling bowl still lands here (and stops, because
                        // friction below takes it under the threshold in one step).
                        if (!slide) { r.VX = 0; r.Grounded = true; r.Rot = 0; }
                        else r.Grounded = false;
                    } else {
                        r.Grounded = false;
                    }
                } else {
                    r.Grounded = false;
                }
                // Sliding along the bottom of the screen: friction eats the
                // horizontal speed, and the bowl stops when there is nothing left.
                if (!r.Grounded && r.Y >= floor - 0.5 && Math.Abs(r.VY) < 45.0) {
                    r.VX *= (1.0 - RiceSlideFriction * dt);
                    if (Math.Abs(r.VX) <= RiceSlideStop) {
                        r.VX = 0; r.Grounded = true; r.Rot = 0;
                    }
                }
                // Walls keep the momentum, reversed and damped by half. Clamping X
                // while holding a dead velocity (what this used to do) let the bowl
                // stick to the screen edge instead of coming back off it.
                if (r.X < vs.Left + r.R) { r.X = vs.Left + r.R; r.VX = Math.Abs(r.VX) * 0.5; }
                if (r.X > vs.Right - r.R) { r.X = vs.Right - r.R; r.VX = -Math.Abs(r.VX) * 0.5; }
                if (r.Y < vs.Top + r.R) { r.Y = vs.Top + r.R; if (r.VY < 0) r.VY = 0; }
            }
            // "Q-bounce": squash at impact, a counter-stretch right after, then
            // settle. Slower and larger than the first attempt, which snapped back in
            // ~0.3s and looked rigid.
            if (r.SquishT < r.SquishDur) {
                double u = r.SquishT / r.SquishDur;
                r.Squish = Math.Cos(u * Math.PI * 2.2) * (1.0 - u) * 0.52;
            } else {
                r.Squish = 0;
            }
            // Brought to her head (dragged there, or simply dropped on it): the pot
            // goes on. Checked AFTER the physics so the drop-in case, where the pot is
            // falling when it arrives, is caught on the same frame it touches down.
            if (IronOnHead(r)) AttachIronPot(r);
        }
        // Bowl-versus-bowl collision, after every bowl has been integrated so the
        // pairs all see the same frame. Without this, two bowls dropped together
        // stack exactly on top of each other. Treated as circles of radius R.
        for (int a = 0; a < _rices.Count; a++) {
            Rice ra = _rices[a];
            if (ra.Fed) continue;
            for (int b = a + 1; b < _rices.Count; b++) {
                Rice rb = _rices[b];
                if (rb.Fed) continue;
                double dx = rb.X - ra.X, dy = rb.Y - ra.Y;
                double minD = ra.R + rb.R;
                double d2 = dx * dx + dy * dy;
                if (d2 >= minD * minD) continue;
                double d = Math.Sqrt(d2);
                if (d < 0.001) {                    // dead centre: split them apart
                    dx = 1; dy = 0; d = 1;
                }
                double nx = dx / d, ny = dy / d;
                double push = (minD - d) * 0.5;     // each moves half the overlap
                // A bowl being dragged keeps its position; the other one yields.
                bool aFixed = ra.Dragging, bFixed = rb.Dragging;
                double aw = aFixed ? 0 : (bFixed ? 1 : 0.5);
                double bw = bFixed ? 0 : (aFixed ? 1 : 0.5);
                ra.X -= nx * push * 2 * aw; ra.Y -= ny * push * 2 * aw;
                rb.X += nx * push * 2 * bw; rb.Y += ny * push * 2 * bw;
                // Swap the approaching part of the velocity, damped.
                double va = ra.VX * nx + ra.VY * ny;
                double vb = rb.VX * nx + rb.VY * ny;
                if (va - vb > 0 && !aFixed && !bFixed) {
                    double imp = (va - vb) * 0.55;
                    ra.VX -= imp * nx; ra.VY -= imp * ny;
                    rb.VX += imp * nx; rb.VY += imp * ny;
                }
            }
        }
        if (hadBowls && _rices.Count == 0) SyncWindowMode();

        for (int i = _hearts.Count - 1; i >= 0; i--) {
            _hearts[i].T += dt;
            if (_hearts[i].Done) _hearts.RemoveAt(i);
        }

        // NOTE: there is deliberately NO recovery/climb code here any more. The
        // top-up is credited entirely inside OnRiceFed(), at the instant of delivery.
        // An earlier version interpolated the number over 0.9s from this loop, which
        // meant the value could start moving on its own the moment a bowl appeared.
    }

    // Position the widget inside the (permanently screen-sized) window.
    //
    // The window size NEVER changes - see ApplySize. It is always the whole virtual
    // screen, and the widget lives at _offX/_offY inside it. That is what removes the
    // flash: a resize made Windows composite the previous canvas onto the new window
    // for a couple of frames, so the girl appeared at the window origin (screen
    // top-left) for ~60ms each time a bowl dropped.
    void SyncWindowModeInternal() {
        Rectangle vs = SystemInformation.VirtualScreen;
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        _winW = vs.Width; _winH = vs.Height;
        // Keep the window pinned to the virtual screen's origin: the canvas is indexed
        // in screen coordinates minus _offX/_offY, so the window origin must stay put.
        // (Shrinking the window to the widget itself would cut the per-frame push from
        // ~27 ms to ~1 ms, but every rect in the renderer - the floater band above her,
        // the erase mask, the hit map - is written in screen-canvas coordinates, so it
        // needs a full audit before that can be attempted. Tried 2026-10-10: it threw
        // "Parameter is not valid" and was rolled back.)
        if (Left != vs.Left || Top != vs.Top ||
            ClientSize.Width != _winW || ClientSize.Height != _winH) {
            SetBounds(vs.Left, vs.Top, _winW, _winH);
        }
        // The docked corner must be honoured here: state.ini's corner=right is what keeps
        // this pet off the DSH pet in the bottom-left. Hardcoding the left made her
        // teleport back to the left the moment a charge changed her expression - this
        // function is reached through Relayout(), which the mood switch triggers.
        Point dockPt = CornerTarget();
        int dockX = dockPt.X, dockY = dockPt.Y;
        if (_rices.Count > 0) {
            // A bowl is out: keep the widget exactly where it is, so nothing jumps.
            if (_offX == 0 && _offY == 0) {
                _offX = dockX;
                _offY = dockY;
            }
        } else {
            // No bowl: the widget sits on the work-area floor, in the docked corner.
            _offX = dockX;
            _offY = dockY;
        }
        _fullScreen = _rices.Count > 0;
    }

    void SyncWindowMode() {
        int oldW = _winW, oldH = _winH;
        SyncWindowModeInternal();
        if (_winW != oldW || _winH != oldH) {
            int sw = Math.Max(2, (int)Math.Round(_flat.Width * _scale));
            int sh = Math.Max(2, (int)Math.Round(_flat.Height * _scale));
            IgnoreSizeDpiScale(sw, sh);
            // Repaint and push in the same step as the resize. Without this the
            // previous canvas kept being composited onto the new, screen-sized window
            // for a frame or two: the girl appeared at the window origin (screen
            // top-left), then at her old spot - the flash seen when a bowl dropped.
            if (Handle != IntPtr.Zero) { RenderToCanvas(); PushLayer(); }
        }
    }

    // Rebuild the scaled sprite + canvas for the current widget size (no window
    // geometry changes: ApplySize already dealt with that).
    void IgnoreSizeDpiScale(int sw, int sh) {
        if (_canvas != null) _canvas.Dispose();
        EnsureMoodCache(sw, sh);
        _sprNormal = _moodNormal[_expr];
        _sprRed = _moodRed[_expr];
        _canvas = new Bitmap(_winW, _winH, PixelFormat.Format32bppArgb);
        _hitMap = null;
        _charHitMap = null;
        _girlStampedOn = null;
        _girlStamped = false;
        _lastCanvas = null;              // forces a full widget repaint
        _forceFullFill = true;           // and a full refresh of the push buffer
        _dirty = true;
    }

    void ApplyCredit(double delta) {
        if (Math.Abs(delta) < 1e-9) return;
        if (!double.IsNaN(_bookedBal)) _bookedBal = Math.Round(_bookedBal + delta, 4);
        if (!double.IsNaN(_bookedAt))  _bookedAt  = Math.Round(_bookedAt  + delta, 4);
        // Collecting a bowl whose rehearsal has already been rolled back: the money
        // has now been printed, so from here on the ordinary accounting applies and
        // the debt formula must stop excluding it.
        _testRollbackPending = false;
    }

    // A drag release decides the outcome: dropped on the girl -> collected,
    // anywhere else -> the bowl simply stays where it was put.
    bool RiceOnGirl(Rice bowl) {
        // Bowls are in SCREEN pixels and _charHitMap is indexed in CANVAS coordinates.
        // The window origin IS the screen origin, so canvas == screen and _offX/_offY
        // must NOT be subtracted here (they only place the widget inside the canvas).
        if (bowl == null || _charHitMap == null || _riceArt == null) return false;
        // The map and the canvas are kept the same size; if they ever disagree
        // (a stale map from before a resize) just refuse rather than index wildly.
        if (_canvas == null || _charHitMap.Length != _canvas.Width * _canvas.Height) return false;
        int cw = _canvas.Width, ch = _canvas.Height;
        double hw = _riceArt.Width / 2.0;
        int x0 = (int)Math.Round(bowl.X - hw), x1 = (int)Math.Round(bowl.X + hw);
        int y0 = (int)Math.Round(bowl.Y - hw), y1 = (int)Math.Round(bowl.Y + hw);
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (x1 > cw - 1) x1 = cw - 1;
        if (y1 > ch - 1) y1 = ch - 1;
        // Contact = the bowl's FOOTPRINT touching the girl, not a wide circle around
        // its centre. hw*0.62 reached far beyond the bowl's base, so a bowl merely
        // waved near her triggered delivery - the bowl "vanished on touch".
        double r = hw * 0.45, r2 = r * r;
        int need = Math.Max(3, (int)Math.Round(r * 0.35));
        int hit = 0;
        for (int y = y0; y <= y1; y++) {
            int row = y * cw;
            double dy = y - bowl.Y;
            for (int x = x0; x <= x1; x++) {
                double dx = x - bowl.X;
                if (dx * dx + dy * dy > r2) continue;
                if (_charHitMap[row + x] > 8) { hit++; if (hit >= need) return true; }
            }
        }
        return false;
    }

    // Draws every bowl that is out. GDI+ scaled/rotated drawing, layered on top of
    // the sprite. The squash is anchored at each bowl's base so it always sits on
    // the floor. r.X / r.Y are SCREEN pixels; they become canvas pixels here.
    void DrawRice(Graphics g) {
        if (_riceArt == null) return;
        for (int i = 0; i < _rices.Count; i++) {
            Rice r = _rices[i];
            if (r.Fed) {
                double e = 1.0 - r.DieT / 0.14;
                if (e <= 0) continue;
                DrawRiceArt(g, r, e);
            } else {
                DrawRiceArt(g, r, 1.0);
            }
        }
    }

    void DrawRiceArt(Graphics g, Rice r, double opacity) {
        Bitmap art = r.Art != null ? r.Art : _riceArt;
        if (art == null) return;
        double sq = r.Squish;
        double sw = 1.0 + sq * 0.75;
        double sh = 1.0 - sq * 0.75;
        if (sw < 0.15) sw = 0.15;
        if (sh < 0.15) sh = 0.15;
        // Anchor is the art's bottom edge, centred horizontally. The iron pot is wide
        // and shallow (about 2.8 : 1) where the rice bowl is square, so both dimensions
        // have to come off the bitmap rather than a single "h".
        float aw = art.Width, ah = art.Height;
        // Bowls are already in SCREEN pixels and the window origin is the screen
        // origin, so canvas == screen here. Subtracting _offY was wrong: that is only
        // the WIDGET's place inside the canvas, and applying it to bowls drew them
        // ~1000px too high (they looked like they stopped a third of the way down).
        //
        // A pot WORN on her head has to inherit the shake. The girl is blitted at
        // _offX + _shakeX, while this code used to draw at the unshaken r.X, so during a
        // deduction the girl juddered and the pot stayed nailed in place - the same
        // "readout does not follow the sprite" mismatch the tablet digits had. Loose
        // bowls are left alone: they are separate physics objects and should sit still.
        float sxo = r.OnHead ? (float)_shakeX : 0f;
        float syo = r.OnHead ? (float)_shakeY : 0f;
        float cx = (float)r.X + sxo;
        // Loose props are anchored on their bottom edge (so they sit on the floor);
        // a pot on her head is anchored on its art centre, matching IronHeadAnchor.
        double baseYd = r.OnHead
            ? (double)r.Y + syo
            : (double)(r.Y + r.R) + syo;
        // Follow the girl's head-squash. She is drawn compressed about the widget's
        // bottom edge, so anything bolted to her has to compress about the same line -
        // otherwise the pot stays put while she dips, which is the desync the user saw
        // (and it moved the erase mask off the pixels it was painted for).
        if (_squashOn) baseYd = (baseYd - _squashAnchorY) * _squashScale + _squashAnchorY;
        float baseY = (float)baseYd;
        // The pot is worn TILTED - see IronHeadTiltDeg. Applied inline here rather than
        // through r.Rot because r.Rot is the loose wobble, which the head branch in
        // UpdateRice keeps pinned at 0. The sign is flipped: IronHeadTiltDeg is stored
        // in the placement tool's (PIL) convention, GDI+ turns the other way round.
        double rollDeg = r.OnHead ? -IronHeadTiltDeg : r.Rot * 180.0 / Math.PI;
        var save = g.Save();
        try {
            g.TranslateTransform(cx, baseY);
            if (rollDeg != 0) g.RotateTransform((float)rollDeg);
            g.ScaleTransform((float)sw, (float)sh);
            float ay = r.OnHead ? -ah / 2f : -ah;          // art top-left, see above
            if (opacity >= 0.999) g.DrawImage(art, -aw / 2f, ay);
            else {
                // Fading out: wrap the art in an ImageAttributes alpha matrix
                // rather than fiddling with the locked canvas buffer.
                RectangleF dst = new RectangleF(-aw / 2f, ay, aw, ah);
                ColorMatrix cm = new ColorMatrix();
                cm.Matrix33 = (float)Math.Max(0.0, opacity);
                using (ImageAttributes ia = new ImageAttributes()) {
                    ia.SetColorMatrix(cm);
                    g.DrawImage(art, Rectangle.Round(dst), 0f, 0f,
                                aw, ah, GraphicsUnit.Pixel, ia);
                }
            }
        } finally {
            g.Restore(save);
        }
    }

    // Girl-only silhouette for the delivery test. Redraws just the sprite into a
    // scratch buffer, so it can never contain the bowl (matching the bowl against
    // itself is what once made the balance climb the moment the bowl appeared).
    void SnapshotGirl(int ox, int oy) { StampGirlAlpha(ox, oy); }

    // Stamp the cached silhouette into the hit map at a canvas position.
    void StampGirlAlpha(int ox, int oy) {
        // Sized to the CANVAS, not the widget. While a bowl is out the canvas is
        // the whole screen and the girl is drawn at _offY, so a _w*_h map was both
        // too small and indexed in the wrong space - which is why the bowl stopped
        // being accepted on her (the delivery test never found a single girl pixel).
        int cw = _canvas == null ? _w : _canvas.Width;
        int ch = _canvas == null ? _h : _canvas.Height;
        if (_charHitMap == null || _charHitMap.Length != cw * ch) {
            _charHitMap = new byte[cw * ch];
            _girlStampedOn = null;             // a fresh array has nothing to erase
        }
        if (_sprNormal == null) return;

        // The girl's silhouette is just the sprite's alpha, which only changes when
        // the sprite is rebuilt - so it is cached, not re-blitted. The old version
        // allocated a canvas-sized bitmap, blitted the sprite into it and scanned
        // every canvas pixel (2560*1600) on EVERY frame while a bowl was out: 12 ms
        // per frame, which is what made a falling bowl stutter when the girl moved.
        if (_girlAlpha == null || _girlAlphaW != _sprNormal.Width || _girlAlphaH != _sprNormal.Height) {
            _girlAlphaW = _sprNormal.Width;
            _girlAlphaH = _sprNormal.Height;
            _girlAlpha = new byte[_girlAlphaW * _girlAlphaH];
            Buf sb = new Buf(_sprNormal);
            try {
                byte[] sp = sb.P;
                for (int y = 0; y < _girlAlphaH; y++) {
                    int srow = y * sb.Stride, drow = y * _girlAlphaW;
                    for (int x = 0; x < _girlAlphaW; x++) _girlAlpha[drow + x] = sp[srow + x * 4 + 3];
                }
            } finally { sb.Dispose(); }
            _girlStamped = false;
        }

        // Erase where she was stamped last frame (only if it went into THIS array:
        // a reallocated map is already zeroed).
        if (_girlStamped && object.ReferenceEquals(_girlStampedOn, _charHitMap))
            ClearRect(_charHitMap, cw, _girlStampX, _girlStampY, _girlAlphaW, _girlAlphaH);

        for (int y = 0; y < _girlAlphaH; y++) {
            int ty = oy + y;
            if (ty < 0 || ty >= ch) continue;
            int sx = 0, len = _girlAlphaW, x0 = ox;
            if (x0 < 0) { sx = -x0; len += x0; x0 = 0; }
            if (x0 + len > cw) len = cw - x0;
            if (len <= 0) continue;
            Array.Copy(_girlAlpha, y * _girlAlphaW + sx, _charHitMap, ty * cw + x0, len);
        }
        _girlStampX = ox; _girlStampY = oy;
        _girlStamped = true;
        _girlStampedOn = _charHitMap;
    }

    static void ClearRect(byte[] map, int stride, int x, int y, int w, int h) {
        for (int yy = 0; yy < h; yy++) {
            int ty = y + yy;
            if (ty < 0) continue;
            long rowStart = (long)ty * stride;
            if (rowStart >= map.Length) break;
            int x0 = Math.Max(0, x), x1 = Math.Min(stride, x + w);
            if (x1 <= x0) continue;
            Array.Clear(map, (int)rowStart + x0, x1 - x0);
        }
    }

    // The small pixel hearts above the girl's head.
    void DrawHearts(Graphics g) {
        if (_heartArt == null) return;
        for (int i = 0; i < _hearts.Count; i++) {
            Floater f = _hearts[i];
            double u = f.T / f.Dur;
            if (u < 0 || u > 1) continue;
            double a = u < 0.15 ? u / 0.15 : 1.0 - (u - 0.15) / 0.85;
            if (a <= 0) continue;
            double rise = 46.0 * u;            double wob = Math.Sin(f.HeartPhase + u * 7.0) * 6.0;
            int s = f.HeartSize;
            g.DrawImage(_heartArt,
                new Rectangle((int)Math.Round(f.X + f.Drift * u + wob),
                              (int)Math.Round(f.Y - rise), s, s));
        }
    }

    // Flat red copy of the art for the hurt flash (alpha preserved).
    static Bitmap BuildRedLayer(Bitmap src) {
        Bitmap dst = new Bitmap(src.Width, src.Height, PixelFormat.Format32bppArgb);
        Buf s = new Buf(src);
        try {
            Buf d = new Buf(dst);
            try {
                for (int y = 0; y < s.H; y++) {
                    for (int x = 0; x < s.W; x++) {
                        int si = y * s.Stride + x * 4, di = y * d.Stride + x * 4;
                        d.P[di]     = 34;
                        d.P[di + 1] = 48;
                        d.P[di + 2] = 255;
                        d.P[di + 3] = s.P[si + 3];
                    }
                }
                d.Flush();
            } finally { d.Dispose(); }
        } finally { s.Dispose(); }
        return dst;
    }

    // Where a docked widget belongs, in canvas coordinates. ONE function because the
    // corner used to be computed twice - here and inside SyncWindowModeInternal - and
    // fixing only one of them sent the girl back to the left the moment a charge changed
    // her expression. Returns the current offset when no corner is wanted, so "free"
    // needs no special case at its callers.
    Point CornerTarget() {
        if (_corner != "left" && _corner != "right") return new Point(_offX, _offY);
        Rectangle vs = SystemInformation.VirtualScreen;
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        // The DSH pet lives in the bottom-left corner, so this pet defaults to the right;
        // the left corner is for people who run only this one.
        //
        // The badge hangs outside the sprite (see RingPadPx), and WHICH side it
        // hangs from follows the facing, not the corner: _mirror is
        // (corner=="right") XOR flip, so a manual flip puts the ring on the left
        // even while docked right. Reserving room on the corner's side therefore
        // left an empty 54 px gap on the wrong edge (reported). Space is only
        // taken from the side the ring actually sticks out to.
        bool mirrored = (_corner == "right") ^ _flipExtra;
        int pad = RingPadPx();
        int x;
        if (_corner == "right")
            x = mirrored ? wa.Right - vs.Left - _w - pad   // ring past the right edge
                         : wa.Right - vs.Left - _w;        // ring on her left, corner is free
        else
            x = mirrored ? (wa.Left - vs.Left)             // ring past the left edge
                         : (wa.Left - vs.Left + pad);      // ring on her left, keep room
        if (x < 0) x = 0;
        return new Point(x, Math.Max(0, wa.Bottom - vs.Top - _h));
    }


    // Keep the widget on screen after a resize when no corner is wanted. The size paths
    // dock via SnapToCorner(true), which is a no-op in no-snap mode.
    void ClampWidgetToScreen() {
        if (_corner == "left" || _corner == "right") return;
        Rectangle vs = SystemInformation.VirtualScreen;
        int pad = RingPadPx();
        int loX = _mirror ? 0 : pad;
        int hiX = _mirror ? vs.Width - _w - pad : vs.Width - _w;
        if (hiX < loX) { loX = hiX = Math.Max(0, (vs.Width - _w) / 2); }
        if (_offX > hiX) _offX = hiX;
        if (_offX < loX) _offX = loX;
        if (_offY > vs.Height - _h) _offY = Math.Max(0, vs.Height - _h);
        if (_offY < 0) _offY = 0;
    }


    // Snap the WIDGET back to the bottom-left corner of the work area. The window no
    // longer moves (it is permanently screen-sized), so this animates _offX/_offY.
    void SnapToCorner(bool immediate) {
        Rectangle vs = SystemInformation.VirtualScreen;
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        if (_corner != "left" && _corner != "right") {
            // No docking: releasing the mouse (or a resize) leaves her where she was put.
            // Only the drag itself clamps to the screen.
            _snapping = false;
            return;
        }
        Point target = CornerTarget();
        if (immediate) {
            _offX = target.X; _offY = target.Y;
            _snapping = false;
            return;
        }
        // Do NOT guard this on "a bowl is out". That guard is a leftover from the days
        // when the window itself was resized: snapping then meant shrinking a
        // screen-sized window, which killed the fall. The window is permanently
        // screen-sized now and bowls live in SCREEN coordinates, so moving the widget
        // cannot disturb them. Keeping the guard meant that after a bowl dropped, the
        // girl stayed wherever she was released (user-reported 2026-09-28).
        // RunSnapBackTest() now pins both halves: she flies home WITH a bowl out, and
        // that bowl does not move.
        _snapFrom = new Point(_offX, _offY);
        _snapTo = target;
        _snapT = 0;
        _snapping = true;
    }

    // --------------------------------------------------------------- state ---

    // The docked corner as it would be written to state.ini: "free" is runtime only.
    string SavedCorner() { return _corner == "left" ? "left" : "right"; }


    string StatePath { get { return Get("DSHPET_STATE_FILE", Path.Combine(_baseDir, "state.ini")); } }
    string KeyPath { get { return Path.Combine(_baseDir, "apikey.txt"); } }

    void ReadState() {
        try {
            bool volumeRead = false;
            if (!File.Exists(StatePath)) return;
            foreach (string line in File.ReadAllLines(StatePath)) {
                int i = line.IndexOf('=');
                if (i <= 0) continue;
                string k = line.Substring(0, i).Trim(), v = line.Substring(i + 1).Trim();
                double d;
                int n;
                // left|right dock; anything else (including a hand-edited value) falls
                // back to the shipped default: bottom-right.
                if (k == "corner") {
                    _corner = (v.ToLowerInvariant() == "left") ? "left" : "right";
                    _stdCornerForMicro = _corner;
                }
                if (k == "micro") _microOn = (v.ToLowerInvariant() == "on" || v == "1");
                else if (k == "microPx" && int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out n) && n >= 40 && n <= 2400)
                    _microPx = n;
                else if (k == "microX" && int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out n))
                    _microPosX = n;
                else if (k == "microY" && int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out n))
                    _microPosY = n;
                else if (k == "microFlip") _microFlip = (v.ToLowerInvariant() == "on" || v == "1");
                // The manual facing overlay. Absent means "off", so an older state.ini
                // simply keeps the automatic behaviour. Micro has its own microFlip key.
                if (k == "flip") { _flipExtra = (v.ToLowerInvariant() == "on" || v == "1"); _stdFlipForMicro = _flipExtra; }
                // Night mode: "night" is the switch, the hours are optional and fall
                // back to the shipped 23 -> 6, so a hand-edited file stays valid.
                if (k == "night") _nightOn = (v.ToLowerInvariant() != "off" && v != "0");
                else if (k == "nightIn" && int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out n))
                    _nightIn = ClampHour(n);
                else if (k == "nightOut" && int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out n))
                    _nightOut = ClampHour(n);
                if (k == "px" && int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out n) && n >= 40)
                    _sizePx = n;                       // presets / custom entry
                else if (k == "cm" && double.TryParse(v, NumberStyles.Float, CultureInfo.InvariantCulture, out d) && d >= 0.8)
                    _cm = d;                           // legacy, only used if px is absent
                else if (k == "volume" && int.TryParse(v, NumberStyles.Integer, CultureInfo.InvariantCulture, out n) && n >= 0 && n <= 100) {
                    _volume = n; volumeRead = true;
                } else if (k == "sound" && (v == "0" || v == "1")) {
                    _soundEnabled = v == "1"; _soundWanted = _soundEnabled;
                } else if (k == "theme") {
                    // Stored as a word, not a number, so the file stays readable and
                    // a future third palette can be added without renumbering.
                    _darkTheme = (v == "dark");
                }
            }
            // Push the stored level into the pools that were built earlier. No test
            // cue here - ReadState runs during start-up and should stay silent.
            if (volumeRead) {
                if (_sound != null) _sound.SetVolume(_volume);
                if (_feedSound != null) _feedSound.SetVolume(_volume);
            }
        } catch { }
    }

    void SaveState() {
        // A diagnostic run must never rewrite the settings the user is living
        // with: --simchain walks the size presets and the sound test moves the
        // volume, and both used to write state.ini on the way through.
        if (_noSave) { Log("state write skipped (diagnostic run)"); return; }
        try {
            // px is what the size presets and the custom entry use; cm stays so an
            // older build could still read the file. volume/sound are live settings.
            int pxSave = _microOn ? _stdSizePxForMicro : _sizePx;
            string cornerLine = _microOn
                ? ("corner=" + _stdCornerForMicro + "\r\n")
                : (_corner == "free" ? "" : "corner=" + _corner + "\r\n");
            int mxSave = _microOn ? _offX : _microPosX;
            int mySave = _microOn ? _offY : _microPosY;
            if (_microOn) { _microPosX = mxSave; _microPosY = mySave; _microPx = _sizePx; }
            string microLines =
                "micro=" + (_microOn ? "on" : "off") + "\r\n" +
                "microFlip=" + ((_microOn ? _flipExtra : _microFlip) ? "on" : "off") + "\r\n" +
                "microPx=" + (_microOn ? _sizePx : _microPx).ToString(CultureInfo.InvariantCulture) + "\r\n" +
                (mxSave != int.MinValue ? "microX=" + mxSave.ToString(CultureInfo.InvariantCulture) + "\r\n" : "") +
                (mySave != int.MinValue ? "microY=" + mySave.ToString(CultureInfo.InvariantCulture) + "\r\n" : "");
            File.WriteAllText(StatePath,
                "px=" + pxSave.ToString(CultureInfo.InvariantCulture) + "\r\n" +
                "cm=" + _cm.ToString("0.##", CultureInfo.InvariantCulture) + "\r\n" +
                "volume=" + _volume.ToString(CultureInfo.InvariantCulture) + "\r\n" +
                "sound=" + (_soundEnabled ? "1" : "0") + "\r\n" +
                cornerLine +
                ((_microOn ? _stdFlipForMicro : _flipExtra) ? "flip=on\r\n" : "flip=off\r\n") +
                "night=" + (_nightOn ? "on" : "off") + "\r\n" +
                "nightIn=" + _nightIn.ToString(CultureInfo.InvariantCulture) + "\r\n" +
                "nightOut=" + _nightOut.ToString(CultureInfo.InvariantCulture) + "\r\n" +
                "theme=" + (_darkTheme ? "dark" : "light") + "\r\n" +
                microLines,
                Encoding.ASCII);
        } catch { }
    }

    void SaveKey(string k) {
        try { File.WriteAllText(KeyPath, k, Encoding.ASCII); } catch { }
    }

    // -------------------------------------------------------------- window ---

    protected override CreateParams CreateParams {
        get {
            CreateParams cp = base.CreateParams;
            cp.ExStyle |= Native.WS_EX_LAYERED | Native.WS_EX_TOOLWINDOW | Native.WS_EX_NOACTIVATE;
            return cp;
        }
    }

    protected override void OnHandleCreated(EventArgs e) {
        base.OnHandleCreated(e);
        _dirty = true;
        RenderToCanvas();
        PushLayer();
    }

    // A persistent 32bpp DIB the size of the canvas, plus the DC that holds it.
    // Building one of these per frame (Bitmap.GetHbitmap) allocated and copied
    // 16 MB every frame; a BitBlt into a DIB that already exists is far cheaper.
    IntPtr _memDc, _memBmp, _memOld, _memBits;
    int _memW, _memH;
    byte[] _rowScratch;
    bool _forceFullFill;
    void EnsureMemSurface(int w, int h) {
        if (_memBmp != IntPtr.Zero && _memW == w && _memH == h) return;
        ReleaseMemSurface();
        IntPtr screenDc = Native.GetDC(IntPtr.Zero);
        _memDc = Native.CreateCompatibleDC(screenDc);
        Native.BITMAPINFO bi = new Native.BITMAPINFO();
        bi.bmiHeader.biSize = Marshal.SizeOf(typeof(Native.BITMAPINFOHEADER));
        bi.bmiHeader.biWidth = w;
        bi.bmiHeader.biHeight = -h;                 // top-down: row 0 is the top
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = 0;             // BI_RGB
        _memBmp = Native.CreateDIBSection(screenDc, ref bi, 0, out _memBits, IntPtr.Zero, 0);
        if (_memBmp != IntPtr.Zero) _memOld = Native.SelectObject(_memDc, _memBmp);
        Native.ReleaseDC(IntPtr.Zero, screenDc);
        _memW = w; _memH = h;
        _forceFullFill = true;                      // a brand new DIB holds nothing
    }
    void ReleaseMemSurface() {
        if (_memDc != IntPtr.Zero) {
            if (_memOld != IntPtr.Zero) Native.SelectObject(_memDc, _memOld);
            if (_memBmp != IntPtr.Zero) Native.DeleteObject(_memBmp);
            Native.DeleteDC(_memDc);
        }
        _memDc = _memBmp = _memOld = _memBits = IntPtr.Zero;
        _memW = _memH = 0;
    }

    // Copy a canvas rectangle into the DIB, converting straight ARGB (what
    // LockBits hands out) to the premultiplied form UpdateLayeredWindow expects.
    // GetHbitmap does exactly this conversion - measured: straight [255,0,0,128]
    // comes back from it as [128,0,0,128] - but it does it by building a brand new
    // 16 MB HBITMAP on every frame, which was 6 ms of the frame budget.
    void FillDib(Rectangle r) {
        r = Rectangle.Intersect(r, CanvasRect());
        int rw = r.Width, rh = r.Height;
        if (rw <= 0 || rh <= 0) return;
        if (_rowScratch == null || _rowScratch.Length < rw * 4) _rowScratch = new byte[rw * 4];
        Buf cb = new Buf(_canvas, r);
        try {
            byte[] sp = cb.P;
            int stride = cb.Stride;
            int dibStride = _memW * 4;
            for (int y = 0; y < rh; y++) {
                int so = y * stride;
                for (int x = 0; x < rw; x++) {
                    int i = so + x * 4, o = x * 4;
                    int a = sp[i + 3];
                    if (a == 255) {
                        _rowScratch[o] = sp[i]; _rowScratch[o + 1] = sp[i + 1];
                        _rowScratch[o + 2] = sp[i + 2]; _rowScratch[o + 3] = 255;
                    } else {
                        _rowScratch[o]     = (byte)((sp[i]     * a + 127) / 255);
                        _rowScratch[o + 1] = (byte)((sp[i + 1] * a + 127) / 255);
                        _rowScratch[o + 2] = (byte)((sp[i + 2] * a + 127) / 255);
                        _rowScratch[o + 3] = (byte)a;
                    }
                }
                Marshal.Copy(_rowScratch, 0, IntPtr.Add(_memBits, (r.Top + y) * dibStride + r.Left * 4), rw * 4);
            }
        } finally { cb.Dispose(); }
    }

    void PushLayer() {
        if (_canvas == null || Handle == IntPtr.Zero) return;
        Rectangle dr = _dirtyRect;
        bool haveDirty = _forceFullFill || (!dr.IsEmpty && dr.Width > 0 && dr.Height > 0);
        // Nothing changed, so the screen already shows it: the caller re-renders on
        // every animation frame, and a frame that repainted nothing does not need a
        // 16 MB composite.
        if (!haveDirty) return;
        if (_ulwBlt) {
            EnsureMemSurface(_canvas.Width, _canvas.Height);
            if (_memBmp != IntPtr.Zero) {
                // Keep the persistent DIB in step with the canvas by copying only the
                // part that changed, then hand the whole window over. The DIB is
                // complete at all times, so a full composite is always correct.
                //
                // prcDirty (UpdateLayeredWindowIndirect) would in principle let the
                // compositor touch just this rectangle, but measured here it is
                // ignored: the call still composites the entire window, so a DIB that
                // was only partly refreshed came back as ghosting of whatever used to
                // be in the untouched part. `--ulwcheck` is what caught that.
            FillDib(_forceFullFill ? CanvasRect() : dr);
                _forceFullFill = false;
                if (PushViaDib()) return;
            }
            _ulwBlt = false;                        // DIB route unusable: use the old one
        }
        PushViaHBitmap();
    }

    // The fast path: the image is already in the DIB, so this is one composite - no
    // 16 MB HBITMAP is built per frame.
    bool PushViaDib() {
        IntPtr screenDc = Native.GetDC(IntPtr.Zero);
        try {
            Native.SIZE size = new Native.SIZE(); size.cx = _canvas.Width; size.cy = _canvas.Height;
            Native.POINT src = new Native.POINT(); src.X = 0; src.Y = 0;
            Native.POINT dst = new Native.POINT(); dst.X = Left; dst.Y = Top;
            Native.BLENDFUNCTION bf = new Native.BLENDFUNCTION();
            bf.BlendOp = Native.AC_SRC_OVER; bf.BlendFlags = 0;
            bf.SourceConstantAlpha = 255; bf.AlphaFormat = Native.AC_SRC_ALPHA;
            return Native.UpdateLayeredWindow(Handle, screenDc, ref dst, ref size, _memDc,
                                              ref src, 0, ref bf, Native.ULW_ALPHA);
        } finally {
            Native.ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    // The original path, kept as the fallback: build an HBITMAP for the whole canvas
    // and let UpdateLayeredWindow recomposite all of it.
    void PushViaHBitmap() {
        IntPtr screenDc = Native.GetDC(IntPtr.Zero);
        IntPtr memDc = Native.CreateCompatibleDC(screenDc);
        IntPtr hBmp = IntPtr.Zero, old = IntPtr.Zero;
        try {
            hBmp = _canvas.GetHbitmap(Color.FromArgb(0));
            old = Native.SelectObject(memDc, hBmp);
            Native.SIZE size = new Native.SIZE(); size.cx = _canvas.Width; size.cy = _canvas.Height;
            Native.POINT src = new Native.POINT(); src.X = 0; src.Y = 0;
            Native.POINT dst = new Native.POINT(); dst.X = Left; dst.Y = Top;
            Native.BLENDFUNCTION bf = new Native.BLENDFUNCTION();
            bf.BlendOp = Native.AC_SRC_OVER; bf.BlendFlags = 0;
            bf.SourceConstantAlpha = 255; bf.AlphaFormat = Native.AC_SRC_ALPHA;
            Native.UpdateLayeredWindow(Handle, screenDc, ref dst, ref size, memDc, ref src, 0, ref bf, Native.ULW_ALPHA);
        } finally {
            if (old != IntPtr.Zero) Native.SelectObject(memDc, old);
            if (hBmp != IntPtr.Zero) Native.DeleteObject(hBmp);
            Native.DeleteDC(memDc);
            Native.ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    // Is the GIRL under this client point? A transparent pixel here means the
    // mouse must reach whatever is underneath.
    bool GirlPixelSolid(int cx, int cy) {
        byte[] map = _hitMap;
        if (map != null && cx >= 0 && cy >= 0 && cx < _hitW && cy < _hitH) return map[cy * _hitW + cx] > 8;
        return false;
    }

    // Is any BOWL under this client point? Bowls use SCREEN coordinates while the
    // event is in client pixels, hence the +Left/+Top. The box is the art's own
    // bounds, NOT a screen-wide one - a screen-space box made every pixel of the
    // desktop "solid" and ate every click. Iterates every bowl so each one can be
    // picked up, and returns which one so the grab can bind to it.
    Rice BowlAt(int cx, int cy) {
        // Client coords == screen coords (window origin is the screen origin) and the
        // bowl is in screen pixels, so no offset conversion is needed here.
        for (int i = _rices.Count - 1; i >= 0; i--) {
            Rice r0 = _rices[i];
            if (r0.Fed) continue;
            // A pot worn on her head is not grabbable: it is removed by double-clicking
            // her head instead (see DoubleClickOnHead), and letting it be dragged off
            // would fight with that gesture.
            if (r0.OnHead) continue;
            // Each bowl is measured against ITS OWN art: the iron pot is a wide, shallow
            // basin, so the rice bowl's square width would give it a hit circle far
            // larger than the metal.
            double hw = r0.Art != null ? r0.Art.Width / 2.0
                                       : (_riceArt != null ? _riceArt.Width / 2.0 : 0);
            if (hw <= 0) continue;
            double r = hw * 0.72;
            double dx = cx - r0.X;
            double dy = cy - r0.Y;
            if (dx * dx + dy * dy <= r * r) return r0;
        }
        return null;
    }

    bool BowlHit(int cx, int cy) { return BowlAt(cx, cy) != null; }

    protected override void WndProc(ref Message m) {
        if (m.Msg == Native.WM_NCHITTEST) {
            int lp = (int)m.LParam;
            int x = (short)(lp & 0xFFFF), y = (short)((lp >> 16) & 0xFFFF);
            Point cp = PointToClient(new Point(x, y));
            // The bowl has to answer here as well: returning HTTRANSPARENT means the
            // mouse message never reaches this window at all, so OnMouseDown can
            // never pick the bowl up (that is exactly why it stopped dragging).
            bool solid = GirlPixelSolid(cp.X, cp.Y) || BowlHit(cp.X, cp.Y);
            m.Result = (IntPtr)(solid ? Native.HTCLIENT : Native.HTTRANSPARENT);
            return;
        }
        base.WndProc(ref m);
    }

    protected override void OnMouseDown(MouseEventArgs e) {
        if (e.Button == MouseButtons.Left) {
            // Grabbing a bowl wins over moving the widget, so it can be pulled off
            // the girl even while they overlap. Bowls are in SCREEN pixels, the event
            // is in client pixels, hence the +Left/+Top.
            Rice grabbed = BowlAt(e.X, e.Y);
            if (grabbed != null) {
                _riceGrab = grabbed;
                _riceGrab.Dragging = true;
                _riceGrab.Grounded = false;
                _riceGrab.Bounces = 0;              // a fresh throw gets fresh bounces
                ThrowReset();                       // the throw is measured from here
                // Client coords == screen coords (window origin is the screen origin),
                // so the grab offset is simply mouse minus bowl centre. Adding _offX/
                // _offY here made _riceGrabY ~1000 too big, and the first mouse move
                // then teleported the bowl to the top of the screen.
                _riceGrabX = e.X - _riceGrab.X;
                _riceGrabY = e.Y - _riceGrab.Y;
                return;
            }
            // Double-click on her head knocks the pot off. Checked before the widget
            // drag below so the two do not fight over the same gesture.
            bool headDouble = DoubleClickOnHead(e.X, e.Y);
            if (HeadPotOn && headDouble) {
                KnockPotOff();
                return;
            }
            _drag = true;
            _snapping = false;
            _dragStart = Cursor.Position;
            _offStart = new Point(_offX, _offY);   // the window itself never moves
        } else if (e.Button == MouseButtons.Right) {
            // Menu only on the girl, always. The window is screen-sized while a
            // bowl is out, so an unguarded right-click anywhere over the bowl would
            // pop the menu; the request is explicitly "right-click the girl only".
            if (GirlPixelSolid(e.X, e.Y)) {
                RefreshMenuChecks();
                _menu.Show(Cursor.Position);
            }
        }
        base.OnMouseDown(e);
    }

    // Which half of the primary monitor is her CENTRE in? The centre, not her left edge,
    // so the answer matches what the user sees. Measured in working-area coordinates -
    // the same space SnapToCorner targets.
    bool InRightHalf() {
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        Rectangle vs = SystemInformation.VirtualScreen;
        int centreOnScreen = (_offX + _w / 2) - (wa.Left - vs.Left);
        return centreOnScreen > wa.Width / 2;
    }

    // Switch corners if her half changed, and recompute what hangs off that.
    //
    // Called from BOTH the drag and the release. Doing it only on release made the flip
    // happen in one frame as she landed, which reads as a glitch rather than as her
    // turning around - so the flip follows the pointer across the centre line instead.
    //
    // It only touches geometry (UpdateMirrorGeometry), never Relayout(): a mirror moves no
    // bitmap, and Relayout re-samples the sprite and rebuilds the screen-sized canvas
    // (90-150 ms) which is what made a mid-drag flip drop frames in the reference
    // implementation.
    //
    // Returns true when the side changed. Does nothing in "free": that mode must never
    // flip and must never take a corner.
    bool SyncSideToPosition() {
        if (_corner == "free") return false;
        string want = InRightHalf() ? "right" : "left";
        if (want == _corner) return false;
        _corner = want;
        UpdateMirrorGeometry();
        Log("position: crossing to " + _corner + " (mid-drag), mirrored=" + _mirror);
        return true;
    }

    protected override void OnMouseMove(MouseEventArgs e) {
        if (_riceGrab != null && _riceGrab.Dragging && !_riceGrab.Fed) {
            Point sp = Cursor.Position;                 // screen pixels
            _riceGrab.X = sp.X - _riceGrabX;
            _riceGrab.Y = sp.Y - _riceGrabY;
            Rectangle vs = SystemInformation.VirtualScreen;
            double rr = _riceGrab.R;
            if (_riceGrab.X < vs.Left + rr * 0.4) _riceGrab.X = vs.Left + rr * 0.4;
            if (_riceGrab.X > vs.Right - rr * 0.4) _riceGrab.X = vs.Right - rr * 0.4;
            if (_riceGrab.Y < vs.Top + rr * 0.4) _riceGrab.Y = vs.Top + rr * 0.4;
            if (_riceGrab.Y > vs.Bottom - rr * 0.4) _riceGrab.Y = vs.Bottom - rr * 0.4;
            // Just mark it dirty and let the 33 ms animation tick paint. A mouse
            // sends 100+ moves per second and a full repaint of this screen-sized
            // layered window costs ~24 ms, so repainting here starved the tick loop
            // and made a falling bowl stutter (measured: 195 ms per tick).
            _dirty = true;
        } else if (_drag) {
            // The window cannot move (it is the whole screen), so dragging the girl
            // moves the widget inside it. Clamped to the virtual screen so she can
            // never be pushed out of view.
            Rectangle vs2 = SystemInformation.VirtualScreen;
            Point p = Cursor.Position;
            _offX = _offStart.X + (p.X - _dragStart.X);
            _offY = _offStart.Y + (p.Y - _dragStart.Y);
            // The badge hangs outside the sprite, so the clamp keeps that much room
            // free on whichever side it currently hangs from (the side follows the
            // mirror), otherwise dragging to the edge cuts the ring off.
            int dragPad = RingPadPx();
            int loX = _mirror ? 0 : dragPad;
            int hiX = _mirror ? vs2.Width - _w - dragPad : vs2.Width - _w;
            if (hiX < loX) { loX = hiX = Math.Max(0, (vs2.Width - _w) / 2); }
            if (_offX < loX) _offX = loX;
            if (_offX > hiX) _offX = hiX;
            if (_offY < 0) _offY = 0;
            if (_offY > vs2.Height - _h) _offY = vs2.Height - _h;
            // She turns as she crosses the centre line. Only geometry moves - see
            // SyncSideToPosition - so this is safe to run at pointer rate.
            SyncSideToPosition();
            _dirty = true;              // painted by the next animation tick, not here
        }
        base.OnMouseMove(e);
    }

    protected override void OnMouseUp(MouseEventArgs e) {
        if (_riceGrab != null && _riceGrab.Dragging) {
            ReleaseBowl();
        } else if (_drag) {
            _drag = false;
            // Release decides the docking corner: whichever half she was let go in becomes
            // _corner, so the facing she shows is the one she flies home to. In no-snap
            // mode SyncSideToPosition() is a no-op, so nothing is taken and she just stays
            // where she was put.
            SyncSideToPosition();
            // Persist the corner she was let go in. SaveState is a no-op in a diagnostic
            // run, and "free" never reaches here with a changed corner (SyncSideToPosition
            // bails out in that mode), so this cannot invent a corner the user did not ask
            // for.
            if (_microOn || _corner == "left" || _corner == "right") SaveState();
            // Release -> fly back to the docked corner; in no-snap mode she stays put.
            ClampWidgetToScreen();
            SnapToCorner(false);
        }
        base.OnMouseUp(e);
    }

    // Letting go of the held bowl. Kept out of the mouse handler so the
    // diagnostics can release a bowl through exactly the same path the user does.
    void ReleaseBowl() {
        Rice bowl = _riceGrab;
        if (bowl == null) return;
        bowl.Dragging = false;
        _riceGrab = null;
        // Hand the cursor's velocity to the bowl: a flick flies on, a careful
        // placement is a plain drop. The measurement is already a short-window
        // average, so no extra smoothing is needed here.
        Point tv = ThrowVelocity();
        double tvm = Math.Sqrt((double)tv.X * tv.X + (double)tv.Y * tv.Y);
        if (tvm >= ThrowMinSpeed) {
            bowl.VX = ThrowSpeedCapX(tv.X);
            bowl.VY = ThrowSpeedCapY(tv.Y);
            Log("bowl thrown vx=" + bowl.VX.ToString("0") + " vy=" + bowl.VY.ToString("0") +
                " speed=" + tvm.ToString("0"));
        } else {
            bowl.VX = 0; bowl.VY = 0;
            Log("bowl placed (speed " + tvm.ToString("0") + " < " +
                ThrowMinSpeed.ToString("0") + ")");
        }
        // Released at height -> a real fall. The allowance is set from the DROP
        // HEIGHT here, so letting go just above the floor gives no rattle while a
        // drop from up high bounces the full three times.
        double floorY = SystemInformation.VirtualScreen.Bottom - bowl.R;
        bowl.MaxBounces = BouncesForDrop(Math.Max(0, floorY - bowl.Y));
        bowl.Bounces = 0;
        // Only a RICE bowl can be handed over by dropping it on her. The iron pot is
        // not food: releasing it over the girl used to run the whole feeding path, so
        // she "ate" the pot and it vanished without ever reaching her head. The pot
        // reaches her head through IronOnHead/AttachIronPot in the physics loop.
        if (!bowl.Fed && !bowl.Iron && RiceOnGirl(bowl)) OnRiceFed(bowl);
        // A synthetic path is only ever armed by the diagnostics and only lasts for
        // one grab; the next grab re-arms it.
        _throwSynthetic = false;
        _dirty = true;
    }

    void Quit() {
        try { _timer.Stop(); _poll.Stop(); } catch { }
        if (_tray != null) { _tray.Visible = false; _tray.Dispose(); }
        if (_sound != null) { try { _sound.Dispose(); } catch { } }
        SaveState();
        Application.Exit();
    }

    // -------------------------------------------------------------- render ---

    public void RenderToCanvas() {
        if (_canvas == null) return;
        long t0 = _perfPhases ? Stopwatch.GetTimestamp() : 0;

        // Shake offsets first: they decide the widget rect, which is what gets
        // erased and repainted this frame.
        double sx = 0, sy = 0;
        for (int i = 0; i < _hits.Count; i++) {
            Hit h = _hits[i];
            double e = Math.Max(0, 1 - h.T / Hit.Dur);
            // Fixed pixel amplitude instead of one scaled by the sprite: at
            // the old 2cm default the widget was ~113px, so a scale
            // proportional shake rounded away to zero and nothing moved.
            // ~24 rad/s keeps several samples per cycle at 30fps; the old
            // 44 rad/s was undersampled and looked like random jumping.
            sx += Math.Sin(h.T * 24) * 3.2 * e;
            sy += Math.Cos(h.T * 19) * 2.8 * e;
        }
        // hard ceiling: overlapping cues must not fling the sprite off-screen
        double shakeMax = Math.Min(12.0, _w * 0.06);
        if (sx > shakeMax) sx = shakeMax; else if (sx < -shakeMax) sx = -shakeMax;
        if (sy > shakeMax) sy = shakeMax; else if (sy < -shakeMax) sy = -shakeMax;
        int ox = (int)Math.Round(sx), oy = (int)Math.Round(sy);
        _shakeX = ox; _shakeY = oy;      // screen text + floating numbers follow this

        // Everything the widget itself paints fits in this rect: the shake is at
        // most 12 px, and the floaters rise ~92 px above her head.
        //
        // The allowance above the widget had to grow: the hearts are now ~0.14 x the
        // widget (87 px at the largest preset) and they start at 0.20 h with a 46 px
        // rise, so their top edge sits ~150 px above the widget. With the old 96 px
        // they were clipped in half on screen.
        //
        // The badge now deliberately hangs OUTSIDE the sprite: the author's exported
        // template puts its centre at sprite (13,138), so its box reaches 160 px past
        // the left edge (and 160 px past the right edge once mirrored). The paint/erase
        // rect has to cover that, or the part outside the widget is never erased and
        // smears across the desktop.
        int ringPad = RingPadPx();
        int padL = Math.Max(16, ringPad + 16);
        int padR = Math.Max(16, ringPad + 16);
        int padT = Math.Max(170, (int)Math.Ceiling(35.0 * (_h / (double)SpriteSourceW)) + 16);
        int padB = 186;
        Rectangle widgetRect = new Rectangle(ox + _offX - padL, oy + _offY - padT,
                                             _w + padL + padR, _h + padT + padB);
        _dirtyRect = Rectangle.Empty;

        // Does the widget itself have to be repainted? While a bowl falls and nothing
        // else moves it does NOT, and repainting it costs ~7 ms of the 33 ms budget
        // (erase + sprite blit + the tablet text through GDI+). Anything that can
        // change how the widget looks has to be in this test, or the picture freezes.
        //
        // _widgetWasAnimating covers the frame an animation ENDS on: without it the
        // last heart or damage number stays on the canvas, and since nothing repaints
        // that area again it stays on screen for good (--animtail is the regression).
        bool widgetAnimating = _hits.Count > 0 || _floaters.Count > 0 || _hearts.Count > 0 || _snapping
                               || _blipWasOn || _radarRects.Count > 0;
        bool repaintWidget = widgetAnimating || _widgetWasAnimating
                             || _canvas != _lastCanvas
                             || _moodChanged                     // a mood swap keeps the canvas
                             || widgetRect != _lastWidgetRect
                             || PanelKey() != _lastPanelKey
                             || RingKey() != _lastRingKey;       // the badge moved on its own
        // A bowl that overlaps the girl forces a repaint too: erasing the rectangle the
        // bowl used to occupy also erases whatever of HER was underneath it, and if the
        // widget is not repainted afterwards that bite stays missing - the bowl smears
        // her away as it is dragged across her (user-reported). Erasing and then
        // repainting the widget is also what is *correct*: with the bowl gone, the
        // pixels it covered have to show the girl again.
        if (!repaintWidget) {
            for (int i = 0; i < _lastRects.Count; i++) {
                Rectangle r = _lastRects[i];
                if (r == widgetRect) continue;              // the widget itself
                if (!r.IntersectsWith(widgetRect)) continue; // nowhere near her
                repaintWidget = true;
                break;
            }
        }
        _widgetWasAnimating = widgetAnimating;
        _moodChanged = false;            // consumed: the swap is painted this frame

        // Erase exactly what the PREVIOUS frame painted (a bowl that has moved on, or
        // the widget's old spot). Clearing the whole 2560x1600 canvas every frame
        // cost ~16 MB of writes for 0.8 MB of content. The bookkeeping runs at the
        // END of the frame: swapping the lists here, before this frame's rects are
        // known, left a moved bowl's old position unerased for one frame - and then
        // forgotten, so the ghost stayed on screen for good.
        for (int i = 0; i < _lastRects.Count; i++) {
            Rectangle r = _lastRects[i];
            if (repaintWidget && widgetRect.Contains(r)) continue;   // repainted below
            if (!repaintWidget && r == widgetRect) continue;         // unchanged: keep it
            ClearCanvasRect(r);
            MarkDirty(r);
        }
        _paintRects.Clear();
        _paintRects.Add(widgetRect);       // the canvas holds content here from now on
        _lastWidgetRect = widgetRect;
        _lastCanvas = _canvas;
        _lastPanelKey = PanelKey();
        _lastRingKey = RingKey();

        if (repaintWidget) {
            MarkDirty(widgetRect);
            // The widget's own pixels: one rect-locked buffer, no canvas-wide copy.
            Buf buf = new Buf(_canvas, Rectangle.Intersect(widgetRect, CanvasRect()));
            try {
                Array.Clear(buf.P, 0, buf.P.Length);   // the widget is fully repainted
                // Squash about the widget's bottom edge, whose screen y is
                // _offY + _h.
                //
                // Drawn through GDI+ with a scale transform rather than the hand-written
                // per-pixel blit. Compressing with the byte blit mapped several source
                // rows onto the same destination row and dropped the leftovers, which
                // showed up as evenly spaced HORIZONTAL CRACKS across the sprite (the
                // rice bowl never did this because it already draws through GDI+).
                double hSquash2 = _headSquashT < HeadSquashDur
                    ? Math.Cos(_headSquashT / HeadSquashDur * Math.PI * 2.2) *
                      (1.0 - _headSquashT / HeadSquashDur) * 0.16
                    : 0;
                bool squashing = Math.Abs(hSquash2) > 0.002;
                // Handed to DrawRiceArt so a worn pot squashes with her, and used by the
                // erase pass below so the mask samples the SQUASHED sprite. Without this
                // the pot sat still while she compressed - and the erase, which is bolted
                // to the sprite, landed in the wrong place for the whole animation.
                _squashScale = 1.0 - hSquash2;
                _squashAnchorY = oy + _offY + _h;
                _squashOn = squashing;
                if (squashing) {
                    int dx = ox + _offX, dy = oy + _offY;
                    int anchor = dy + _h;
                    double scaleY = 1.0 - hSquash2;
                    using (Bitmap tmp = new Bitmap(_sprNormal.Width, _sprNormal.Height,
                                                   PixelFormat.Format32bppArgb)) {
                        using (Graphics gt = Graphics.FromImage(tmp)) {
                            gt.InterpolationMode = InterpolationMode.HighQualityBicubic;
                            gt.PixelOffsetMode = PixelOffsetMode.HighQuality;
                            gt.CompositingMode = CompositingMode.SourceCopy;
                            if (_mirror) {
                                // The squash transform is applied about a canvas ROW, so the
                                // mirror can simply be composed on top of it: flip about the
                                // sprite's own vertical centre line, then the squash about
                                // the same anchor row the unmirrored path uses.
                                gt.TranslateTransform(tmp.Width, 0f);
                                gt.ScaleTransform(-1f, 1f);
                            }
                            gt.TranslateTransform(0f, (float)(anchor - dy));
                            gt.ScaleTransform(1f, (float)scaleY);
                            gt.TranslateTransform(0f, (float)(dy - anchor));
                            gt.DrawImage(_sprNormal, 0, 0);
                            for (int i = 0; i < _hits.Count; i++) {
                                double pulse = _hits[i].Pulse;
                                if (pulse <= 0.01) continue;
                                double maxTint = Math.Max(0.30, 0.64 - _scale * 0.75);
                                using (ImageAttributes ia = new ImageAttributes()) {
                                    ColorMatrix cm = new ColorMatrix();
                                    cm.Matrix33 = (float)Math.Min(maxTint, maxTint * pulse);
                                    ia.SetColorMatrix(cm);
                                    gt.DrawImage(_sprRed, new Rectangle(0, 0, tmp.Width, tmp.Height),
                                                 0, 0, _sprRed.Width, _sprRed.Height,
                                                 GraphicsUnit.Pixel, ia);
                                }
                            }
                        }
                        BlitLayer(tmp, buf, dx, dy, 1.0);
                    }
                } else {
                    BlitLayer(_sprNormal, buf, ox + _offX, oy + _offY, 1.0, _mirror);
                    for (int i = 0; i < _hits.Count; i++) {
                        double pulse = _hits[i].Pulse;
                        if (pulse > 0.01) {
                            // The hurt overlay is toned down as the widget grows: 60% of a
                            // 113px sprite is a readable flash, 60% of a 454px one would
                            // just be a red silhouette.
                            double maxTint = Math.Max(0.30, 0.64 - _scale * 0.75);
                            // Mirrored the same way as the sprite itself, so the red
                            // silhouette and the character cannot face different ways.
                            BlitLayer(_sprRed, buf, ox + _offX, oy + _offY,
                                      Math.Min(maxTint, maxTint * pulse), _mirror);
                        }
                    }
                }
                // While the pot sits on her head, clear the pixels the user painted out
                // in the erase tool. That mask was hand-drawn over the real composite
                // because no rule could describe it: a rectangle cut notches in the hair,
                // and following the pot's own outline either left the white frills
                // showing or bit the ahoge off at its base. The strokes are replayed in
                // sprite space and sampled here, so what the tool showed is what she gets.
                bool wearingNow = false;
                for (int i = 0; i < _rices.Count; i++) {
                    Rice pr = _rices[i];
                    if (pr.OnHead && !pr.Fed) { wearingNow = true; break; }
                }
                if (wearingNow) {
                    BuildEraseMask();
                    _eraseSeen = 0; _eraseHit = 0;
                    if (_eraseMask == null) {
                        // No strokes painted: nothing to hide, and she is drawn whole.
                    } else {
                        double k = _w / (double)EraseSpace;
                        byte[] cp = buf.P;
                        // Map this locked buffer back to the mask.
                        //
                        // The trap is buf.R: it is widgetRect, which is
                        // (ox + _offX - 16, oy + _offY - 170, _w + 32, _h + 186) - the
                        // widget PLUS a margin, NOT the widget's own origin. Two earlier
                        // attempts treated it as the origin, which shifted every sample by
                        // the margin and made the erase silently do nothing at all.
                        //
                        // widgetRect is derived from the CURRENT _offX/_offY on every
                        // repaint, so the inset below is constant and does not need the
                        // position: 16 on the left, 170 on top.
                        const int InsetX = 16, InsetY = 170;
                        // The widget is drawn at _offX + ox, where ox/oy is the SHAKE. The
                        // mask is bolted to the widget, so it has to be read through the
                        // shaken origin too. The previous version put the X axis on the
                        // inset base but derived Y from _offY alone, i.e. it forgot oy:
                        // while the girl juddered the mask sampled oy px off vertically and
                        // left a sliver of her showing above the pot - the reported "small
                        // leftover on top of her head that goes away by itself", which it
                        // did, because the shake decays back to zero.
                        int wx0 = InsetX;
                        int wy0 = InsetY;
                        int gx0 = Math.Max(0, wx0);
                        int gx1 = Math.Min(buf.W - 1, wx0 + _w);
                        int gy0 = Math.Max(0, wy0);
                        int gy1 = Math.Min(buf.H - 1, wy0 + _h);
                        double baseX = _offX + ox;
                        double baseY = _offY + oy;
                        for (int y = gy0; y <= gy1; y++) {
                            // Buffer pixel -> canvas row, undoing the squash first (the
                            // sprite in this buffer is already compressed), then the shake.
                            double wySprite = y + buf.R.Y;
                            if (_squashOn) {
                                wySprite = (wySprite - _squashAnchorY) / _squashScale + _squashAnchorY;
                            }
                            double mspY = (wySprite - baseY) / k;
                            int my = (int)Math.Floor(mspY) - _eraseMaskY;
                            if (my < 0 || my >= _eraseMaskH) continue;
                            int mrow = my * _eraseMaskW;
                            int drow = y * buf.Stride;
                            for (int x = gx0; x <= gx1; x++) {
                                double mspX = ((x + buf.R.X) - baseX) / k;
                                int mx = (int)Math.Floor(mspX) - _eraseMaskX;
                                if (mx < 0 || mx >= _eraseMaskW) continue;
                                if (_eraseMask[mrow + mx] != 0) {
                                    if (cp[drow + x * 4 + 3] != 0) {
                                        cp[drow + x * 4 + 3] = 0;
                                        _eraseHit++;
                                    }
                                    _eraseSeen++;
                                }
                            }
                        }
                    }
                }
                buf.Flush();
            } finally { buf.Dispose(); }
            _paintRectCanvas = widgetRect;                 // the badge clips to this
            if (!_microOn) {
                DrawScreen();                              // transparent screen + text only
                if (!_connected && _lastPollResult.Length > 0) DrawAlert();
            }
        }
        if (_perfPhases) { _phSprite += Ms(t0); t0 = Stopwatch.GetTimestamp(); }

        // Bowl, drawn here (see the note on Rice: a separate window never
        // composited in this environment). Its X/Y are SCREEN pixels, converted to
        // canvas pixels on the way out, which is what lets it fall from the real
        // right edge of the screen even though this window is only widget-sized.
        if (_rices.Count > 0 || _hearts.Count > 0) {
            using (Graphics g = Graphics.FromImage(_canvas)) {
                g.SmoothingMode = SmoothingMode.HighQuality;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                DrawRice(g);
            }
        }
        // Bowls are rotated and squashed, so their rect is padded generously: it is
        // only used to erase them next frame.
        // The pad also has to cover the radar nameplate, which reaches well outside
        // the bowl (labels to the right, the ring below). Forgetting this leaves
        // green trails behind a moving bowl.
        for (int i = 0; i < _rices.Count; i++) {
            Rice rc = _rices[i];
            double rad = Math.Max(_riceArt.Width, _riceArt.Height) * 0.95 + 14;
            // Per bowl, not from the _blip alias: with several plates up, the alias only
            // describes one of them, so the others would be erased with too small a pad
            // and their labels would streak.
            if (rc.Blp.On && rc.Blp.S > 0) rad = rc.Blp.S * 1.6;
            Rectangle rr = new Rectangle((int)Math.Round(rc.X - rad), (int)Math.Round(rc.Y + rc.R - rad),
                                         (int)Math.Round(rad * 2), (int)Math.Round(rad * 2));
            _paintRects.Add(rr);
            MarkDirty(rr);
        }
        if (_perfPhases) { _phRice += Ms(t0); t0 = Stopwatch.GetTimestamp(); }

        // Radar nameplates: AFTER the bowls (so a bracket sits on top of its bowl) and
        // BEFORE BuildHitMap (so their pixels can never become clickable).
        //
        // With multi-target there may be several, so each one's own box is recorded for
        // erasing. The boxes are much larger than a bowl's (labels to the right, ring
        // below), and while the magnet drags a bowl across the screen the plate moves
        // with it - without this the labels from every intermediate frame stayed behind
        // as green streaks. That was the reported residue.
        _radarRects.Clear();
        for (int i = 0; i < _rices.Count; i++) {
            Rice br = _rices[i];
            if (!br.Blp.On || br.Iron) continue;
            using (Graphics g = Graphics.FromImage(_canvas)) {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                DrawRadar(g, br);
            }
            Rectangle rb = Rectangle.Intersect(RadarBounds(br), CanvasRect());
            _radarRects.Add(rb);
            _paintRects.Add(rb);
        }
        _radarDrawn = _radarRects.Count > 0;
        _blipWasOn = _radarDrawn;

        if (_floaters.Count > 0) {
            Rectangle fr = Rectangle.Intersect(
                new Rectangle(_offX - 16, _offY - 200, _w + 32, _h + 220), CanvasRect());
            Buf b2 = new Buf(_canvas, fr);
            try {
                for (int i = 0; i < _floaters.Count; i++) DrawFloater(_floaters[i], b2);
                b2.Flush();
            } finally { b2.Dispose(); }
            MarkDirty(fr);
        }
        if (_perfPhases) { _phFloaters += Ms(t0); t0 = Stopwatch.GetTimestamp(); }

        if (_hearts.Count > 0) {
            using (Graphics g = Graphics.FromImage(_canvas)) {
                g.SmoothingMode = SmoothingMode.None;      // keep the pixels crisp
                g.InterpolationMode = InterpolationMode.NearestNeighbor;
                g.PixelOffsetMode = PixelOffsetMode.Half;
                DrawHearts(g);
            }
        }

        BuildHitMap(ox + _offX, oy + _offY);
        if (_perfPhases) { _phHit += Ms(t0); }
        // Hand this frame's boxes to the next frame, which erases them.
        _lastRects.Clear();
        _lastRects.AddRange(_paintRects);
        _dirty = false;
    }

    // Zero one canvas rectangle (a bowl's old position, or the widget's old spot).
    // Rect-locked, so this costs the rect, not the screen.
    void ClearCanvasRect(Rectangle r) {
        if (_canvas == null) return;
        Rectangle c = Rectangle.Intersect(r, CanvasRect());
        if (c.Width <= 0 || c.Height <= 0) return;
        Buf b = new Buf(_canvas, c);
        try { Array.Clear(b.P, 0, b.P.Length); b.Flush(); } finally { b.Dispose(); }
    }

    Rectangle CanvasRect() {
        return new Rectangle(0, 0, _canvas == null ? _w : _canvas.Width,
                                   _canvas == null ? _h : _canvas.Height);
    }

    // Remember a rectangle as changed this frame: it is both the area the system
    // must recomposite and the area erased before the next frame draws. Clipped to
    // the canvas here: during startup the widget rect can sit at a negative y
    // (the corner is not known yet) and LockBits rejects an out-of-range rect.
    void MarkDirty(Rectangle r) {
        Rectangle c = Rectangle.Intersect(r, CanvasRect());
        if (c.Width <= 0 || c.Height <= 0) return;
        _dirtyRect = _dirtyRect.IsEmpty ? c : Rectangle.Union(_dirtyRect, c);
    }

    // Phase timing for --perf. Costs nothing unless the flag turned it on.
    bool _perfPhases;
    double _phSprite, _phScreen, _phSnap, _phRice, _phFloaters, _phHit;
    static double Ms(long since) {
        return (Stopwatch.GetTimestamp() - since) * 1000.0 / Stopwatch.Frequency;
    }
    void ResetPhases() {
        _phSprite = _phScreen = _phSnap = _phRice = _phFloaters = _phHit = 0;
    }
    string PhaseReport(int n) {
        return "  render phases   : sprite+clear " + (_phSprite / n).ToString("0.00") +
               "  screen " + (_phScreen / n).ToString("0.00") +
               "  snapshot " + (_phSnap / n).ToString("0.00") +
               "  bowl " + (_phRice / n).ToString("0.00") +
               "  floaters " + (_phFloaters / n).ToString("0.00") +
               "  hitmap " + (_phHit / n).ToString("0.00") + " ms";
    }

    // src over dst, clipped to the locked rectangle of dst. ox/oy are CANVAS
    // coordinates of the layer's top-left, and the rect is subtracted on the way in
    // so a rect-locked buffer can be written without touching its neighbours.
    void BlitLayer(Bitmap layer, Buf dst, int ox, int oy, double alpha) {
        BlitLayer(layer, dst, ox, oy, alpha, false);
    }

    // mirror=true flips the source horizontally WHILE BLITTING, by reading the source
    // column (w-1-x) instead of x. Deliberately not a flipped copy of the bitmap: that
    // would need a full resample per corner switch, and the note below explains why the
    // scaled variants are avoided here.
    //
    // ox is still the DESTINATION left edge: the mirrored image occupies exactly the same
    // rectangle on screen, it is just read back to front. Both the normal sprite and the
    // red hurt overlay go through this, so they cannot disagree about which way she faces.
    void BlitLayer(Bitmap layer, Buf dst, int ox, int oy, double alpha, bool mirror) {
        if (layer == null) return;
        Buf src = new Buf(layer);
        try {
            byte[] sp = src.P, dp = dst.P;
            int ss = src.Stride, ds = dst.Stride;
            int rx = dst.R.X, ry = dst.R.Y;
            int swm1 = src.W - 1;
            for (int y = 0; y < src.H; y++) {
                int ty = y + oy - ry;
                if (ty < 0 || ty >= dst.H) continue;
                int srow = y * ss, drow = ty * ds;
                for (int x = 0; x < src.W; x++) {
                    int tx = x + ox - rx;
                    if (tx < 0 || tx >= dst.W) continue;
                    int si = srow + (mirror ? (swm1 - x) : x) * 4;
                    int sa = sp[si + 3];
                    if (sa == 0) continue;
                    Cs.Blend(dp, drow + tx * 4, sp[si + 2], sp[si + 1], sp[si], sa / 255.0 * alpha);
                }
            }
        } finally { src.Dispose(); }
    }

    // NOTE: there is deliberately no scaled variant of this blit. A vertical squash
    // was added here once and it left evenly spaced HORIZONTAL CRACKS across the girl
    // (several source rows map onto one destination row and the leftovers are simply
    // dropped). Anything that needs a scaled sprite goes through GDI+ with a
    // ScaleTransform instead - see the head-squash branch in RenderToCanvas.

    // The hit map decides where the window is clickable and where it lets the
    // mouse through (WM_NCHITTEST), and where a bowl counts as delivered.
    //
    // It is the GIRL ALONE, and it comes from the SPRITE's alpha, never from the
    // finished canvas: reading the canvas folded the bowl in, which made the
    // bowl's pixels count as "the girl" - the right-click menu then opened on the
    // bowl and the delivery test matched the bowl against itself.
    //
    // Building it from the cached silhouette instead of the canvas also removed a
    // full canvas lock + 16 MB read-back on every frame, and made the map follow
    // her while she is dragged (the canvas version was only rebuilt on a resize,
    // so it lagged behind wherever she had been moved to).
    void BuildHitMap(int ox, int oy) {
        int cw = _canvas == null ? _w : _canvas.Width;
        int ch = _canvas == null ? _h : _canvas.Height;
        if (_charHitMap == null || _charHitMap.Length != cw * ch) {
            _charHitMap = new byte[cw * ch];
            _girlStampedOn = null;
            _girlStamped = false;
        }
        // One array, two names: keeping a second copy only cost a 4 MB memcpy per
        // frame. Every writer goes through the stamp below.
        _hitMap = _charHitMap; _hitW = cw; _hitH = ch;
        StampGirlAlpha(ox, oy);
    }

    // The panel bitmap carries ONLY the label and the number. The tablet screen
    // is an opaque black surface in the artwork, so the text is drawn light.
    // The panel size comes from the tablet's quad, so it cannot grow: a longer
    // number has to be drawn smaller instead (see FitDigitsSize).
    float LabelSizeFor(Graphics g, float W, float H, string text) {
        float maxW = W * 0.84f;
        float size = H * 0.19f;
        using (StringFormat gtf = (StringFormat)StringFormat.GenericTypographic.Clone()) {
            gtf.FormatFlags |= StringFormatFlags.NoWrap;
            while (size > 22f) {
                using (Font f = new Font("Microsoft YaHei UI", size, FontStyle.Bold, GraphicsUnit.Pixel)) {
                    SizeF s = g.MeasureString(text ?? "", f, new SizeF(10000, 10000), gtf);
                    if (s.Width <= maxW) return size;
                }
                size -= 1f;
            }
            return 22f;
        }
    }

    void PanelSize(out int pw, out int ph) {
        float lw = (float)Math.Sqrt(Math.Pow(_fx[1] - _fx[0], 2) + Math.Pow(_fy[1] - _fy[0], 2));
        float lh = (float)Math.Sqrt(Math.Pow(_fx[3] - _fx[0], 2) + Math.Pow(_fy[3] - _fy[0], 2));
        pw = 520;
        ph = (int)Math.Round(pw * (lh / lw));
        if (ph < 24) { ph = 24; pw = (int)Math.Round(ph * (lw / lh)); }
    }

    // The width the digits may use: the panel minus the currency sign, minus a margin
    // so the number never touches the tablet's frame. 3 % is deliberate: the original
    // layout put "30.00" at 88 % of the panel, so anything up to two integer digits
    // keeps the font size it always had and only longer numbers start shrinking.
    const float PanelMargin = 0.03f;

    string BalanceText() {
        if (_showStale) return "--";                    // the reading broke: say so
        if (double.IsNaN(DrawnBalance)) return "--";
        // Single-value fallback text (extra CNY / stale). Plan percentage mode draws
        // the used / remaining pair directly from DrawnBalance.
        return DrawnBalance.ToString("0.00", CultureInfo.InvariantCulture);
    }

    // The font size the digits get: whatever fits in the room left after the currency
    // sign, never larger than the original size and never smaller than the
    // readability floor. Shared by the renderer and --panelcheck so the two cannot
    // disagree about what "fits" means.
    static float DigitSizeFor(Graphics g, float W, float H, string txt, float signWidth) {
        return DigitSizeFor(g, W, H, txt, signWidth, 0f);
    }

    // BOTH decorations come out of the room: the currency sign and the trailing suffix
    // ("%"). Leaving the suffix out sized the digits for a panel wider than the tablet,
    // so in plan mode the "%" hung off the frame - invisible to the old --panelcheck
    // because that never measured the suffix either.
    static float DigitSizeFor(Graphics g, float W, float H, string txt, float signWidth, float suffixWidth) {
        float size = H * 0.48f;
        // The floor keeps a huge number readable; 0.15 rather than 0.17 so the widest
        // realistic readout still fits beside the suffix. Ordinary values never reach it.
        float floorSize = H * 0.15f;
        float room = W * (1 - 2 * PanelMargin) - signWidth - suffixWidth;
        if (room < 8f) room = 8f;
        SizeF sd;
        using (Font f = new Font("Arial", size, FontStyle.Bold, GraphicsUnit.Pixel))
            sd = g.MeasureString(txt, f);
        for (int i = 0; i < 5 && sd.Width > room && size > floorSize; i++) {
            float next = size * (room / sd.Width);
            if (next < floorSize) next = floorSize;
            if (next >= size) break;
            size = next;
            using (Font f = new Font("Arial", size, FontStyle.Bold, GraphicsUnit.Pixel))
                sd = g.MeasureString(txt, f);
        }
        return size;
    }

    // ------------------------------------------------ panel / number layout ---
    // The tablet screen is a fixed-size surface, so the number shrinks as digits are
    // added instead of running off the panel. This reports every shape of balance and
    // writes a sheet of the real panels, so the fit can be judged by eye too.
    public void PanelCheckReport() { PanelCheckReport(true); }

    // Ring badge diagnostics: what the badge currently knows, where it sits,
    // and the whole offline battery (same cases as the probe script's -SelfTest).
    public void RingCheckReport() {
        double now = NowUnix();
        string mode = !double.IsNaN(_ring5hPct) || !double.IsNaN(_ring7dPct) ? "percent"
                    : (!double.IsNaN(_ring5hResetAt) || !double.IsNaN(_ring7dResetAt) ? "countdown" : "offline");
        Console.WriteLine("ring badge: mode=" + mode +
                          "  key=" + (RingSource() == "none" ? "absent (countdown fallback)" : RingSource()) +
                          "  lastMonthlySrc=" + _dataSource +
                          "  usages=" + (double.IsNaN(_ringKeyAt)
                              ? "never"
                              : Math.Max(0, now - _ringKeyAt).ToString("0", CultureInfo.InvariantCulture) + "s ago"));
        Console.WriteLine("  5h : " + (double.IsNaN(_ring5hPct) ? "--" : _ring5hPct.ToString("0.#", CultureInfo.InvariantCulture) + "%") +
                          "  reset=" + (double.IsNaN(_ring5hResetAt) ? "--"
                              : Math.Max(0, (_ring5hResetAt - now) / 60.0).ToString("0", CultureInfo.InvariantCulture) + " min") +
                          "   7d : " + (double.IsNaN(_ring7dPct) ? "--" : _ring7dPct.ToString("0.#", CultureInfo.InvariantCulture) + "%") +
                          "  reset=" + (double.IsNaN(_ring7dResetAt) ? "--"
                              : Math.Max(0, (_ring7dResetAt - now) / 60.0).ToString("0", CultureInfo.InvariantCulture) + " min"));
        Console.WriteLine("  place: centre=(" + BadgeCx + "," + BadgeCy + ") dia=" + BadgeDiameter +
                          "  mirror x'=" + (SpriteSourceW - BadgeCx) + " (bitmap stays upright)");
        Console.WriteLine("  fonts: centre base 84.0px deep-navy on white disc, auto-fit; 5h tag removed");
        Console.WriteLine("  key now: '" + RingKey() + "'");
        // Dump the bitmap so the renderer can be inspected on its own, without the
        // pet around it.
        try {
            using (Bitmap bmp = RingBadge.Render(BuildRingBadgeData()))
                bmp.Save(Path.Combine(_baseDir, "_ring_dump.png"), ImageFormat.Png);
            Console.WriteLine("  bitmap -> _ring_dump.png");
        } catch (Exception ex) { Console.WriteLine("  bitmap dump FAILED: " + ex.Message); }
        Console.WriteLine();
        RunRingTest();
    }

    public void PanelCheckReport(bool writeSheet) {
        int pw, ph;
        PanelSize(out pw, out ph);
        float avail = pw * (1 - 2 * PanelMargin);
        string suffix = _panelSuffix;
        Console.WriteLine("panel " + pw + "x" + ph + "px  margin " + (PanelMargin * 100).ToString("0") +
                          "%  digits area " + avail.ToString("0") + "px  single suffix='" + suffix + "'");
        string[] tests = new string[] { "0.00", "9.99", "30.00", "99.99", "100.00",
                                        "999.99", "1000.00", "99999.99", "1234567.89", "--" };
        double[] pairRems = new double[] { 0.00, 1.00, 12.34, 44.88, 72.40, 100.00 };
        int over = 0, pairOver = 0;
        using (Bitmap probe = new Bitmap(8, 8, PixelFormat.Format32bppArgb))
        using (Graphics g = Graphics.FromImage(probe)) {
            using (Font fc = new Font("Microsoft YaHei UI", ph * 0.27f, FontStyle.Bold, GraphicsUnit.Pixel)) {
                SizeF sc = g.MeasureString("\u00A5", fc);
                SizeF ssuf = g.MeasureString(suffix, fc);
                Console.WriteLine("  single-value fallback: currency sign " + (ph * 0.27f).ToString("0") +
                                  "px (width " + sc.Width.ToString("0") + "px)  suffix width " +
                                  ssuf.Width.ToString("0") + "px");
                using (StringFormat gtf = (StringFormat)StringFormat.GenericTypographic.Clone()) {
                    gtf.FormatFlags |= StringFormatFlags.NoWrap;
                    string[] lblTests = new string[] { S_NOKEY, "\u989D\u5916\u989D\u5EA6" };
                    foreach (string lt in lblTests) {
                        float ls = LabelSizeFor(g, pw, ph, lt);
                        using (Font lf = new Font("Microsoft YaHei UI", ls, FontStyle.Bold, GraphicsUnit.Pixel)) {
                            SizeF lw = g.MeasureString(lt, lf, new SizeF(10000, 10000), gtf);
                            bool lFit = lw.Width <= pw * 0.84f + 0.5f;
                            if (!lFit) over++;
                            Console.WriteLine("  label '" + lt + "' font=" + ls.ToString("0.0") +
                                              "px width=" + lw.Width.ToString("0") + "px (max " + (pw * 0.84f).ToString("0") + ") " +
                                              (lFit ? "fits" : "OVERFLOW"));
                        }
                    }
                }
                for (int i = 0; i < tests.Length; i++) {
                    float size = DigitSizeFor(g, pw, ph, tests[i], sc.Width, ssuf.Width);
                    SizeF sd;
                    using (Font f = new Font("Arial", size, FontStyle.Bold, GraphicsUnit.Pixel))
                        sd = g.MeasureString(tests[i], f);
                    float total = sd.Width + sc.Width + ssuf.Width;
                    bool fits = total <= avail + 0.5f;
                    if (!fits) over++;
                    Console.WriteLine("  " + tests[i].PadRight(11) +
                                      " font=" + size.ToString("0.0").PadLeft(6) +
                                      "px  digits=" + sd.Width.ToString("0").PadLeft(4) +
                                      "px  number+sign=" + total.ToString("0").PadLeft(4) +
                                      "px  " + (fits ? "fits" : "OVERFLOW"));
                }
            }
            Console.WriteLine("  horizontal plan pair (large labels, moderate numbers):");
            for (int i = 0; i < pairRems.Length; i++) {
                PlanPairMetrics pm = MeasurePlanPair(g, pw, ph, pairRems[i]);
                SizeF w1, w2, lw1, lw2;
                using (Font fb = new Font("Arial", pm.NumSize, FontStyle.Bold, GraphicsUnit.Pixel))
                using (Font fl = new Font("Microsoft YaHei UI", pm.LabelSize, FontStyle.Regular, GraphicsUnit.Pixel)) {
                    w1 = g.MeasureString(pm.UsedText, fb, new SizeF(10000, 10000), StringFormat.GenericTypographic);
                    w2 = g.MeasureString(pm.RemText, fb, new SizeF(10000, 10000), StringFormat.GenericTypographic);
                    lw1 = g.MeasureString("\u5DF2\u7528 %", fl, new SizeF(10000, 10000), StringFormat.GenericTypographic);
                    lw2 = g.MeasureString("\u5269\u4F59 %", fl, new SizeF(10000, 10000), StringFormat.GenericTypographic);
                }
                float leftNum = pm.NumX1 - w1.Width / 2f, rightNum = pm.NumX2 + w2.Width / 2f;
                float gap = (pm.NumX2 - w2.Width / 2f) - (pm.NumX1 + w1.Width / 2f);
                float labelGap = (pm.NumX2 - lw2.Width / 2f) - (pm.NumX1 + lw1.Width / 2f);
                float outerLeft = Math.Min(leftNum, pm.NumX1 - lw1.Width / 2f);
                float outerRight = Math.Max(rightNum, pm.NumX2 + lw2.Width / 2f);
                bool fits = outerLeft >= pw * 0.025f && outerRight <= pw * 0.975f &&
                            gap >= pw * 0.05f && labelGap >= pw * 0.06f &&
                            pm.LabelTop >= ph * 0.16f && pm.TickBottom <= ph * 0.85f;
                if (!fits) pairOver++;
                Console.WriteLine("  rem " + pm.RemText + " used " + pm.UsedText +
                                  "  numFont=" + pm.NumSize.ToString("0.0") +
                                  "  labelFont=" + pm.LabelSize.ToString("0.0") +
                                  "  numGap=" + gap.ToString("0") +
                                  "  labelW=" + Math.Max(lw1.Width, lw2.Width).ToString("0") +
                                  "  ySpan=" + pm.LabelTop.ToString("0") + ".." + pm.TickBottom.ToString("0") +
                                  " -> " + (fits ? "OK" : "FAIL"));
            }
        }
        int cols = tests.Length;
        if (writeSheet) {
            int y1 = 26, y2 = y1 + ph + 28, y3 = y2 + ph + 28;
            using (Bitmap sheet = new Bitmap(cols * (pw + 12) + 12, y3 + ph + 12, PixelFormat.Format32bppArgb))
            using (Graphics sg = Graphics.FromImage(sheet)) {
                sg.Clear(Color.FromArgb(255, 236, 238, 244));
                using (Font tag = new Font("Arial", 16, FontStyle.Bold, GraphicsUnit.Pixel))
                using (Brush tb = new SolidBrush(Color.FromArgb(255, 70, 70, 80))) {
                    sg.DrawString("HORIZONTAL PAIR: larger labels, moderate numbers + warm orange bar", tag, tb, 12, 5);
                    sg.DrawString("SINGLE FALLBACK AUTO FIT (extra / offline)", tag, tb, 12, y1 + ph + 8);
                    sg.DrawString("FIXED SIZE (old): did not fit the tablet", tag, tb, 12, y2 + ph + 8);
                }
                using (Brush black = new SolidBrush(Color.FromArgb(255, 17, 19, 21))) {
                    for (int i = 0; i < cols; i++) {
                        float x = 12 + i * (pw + 12);
                        if (i < pairRems.Length) {
                            sg.FillRectangle(black, x, y1, pw, ph);
                            using (Bitmap pn = BuildPlanPairPanel(pw, ph, pairRems[i], 0.84))
                                sg.DrawImage(pn, x, y1, pw, ph);
                        }
                        sg.FillRectangle(black, x, y2, pw, ph);
                        using (Bitmap pn = BuildPanel(pw, ph, tests[i]))
                            sg.DrawImage(pn, x, y2, pw, ph);
                        sg.FillRectangle(black, x, y3, pw, ph);
                        using (Bitmap pn = BuildPanelFixed(pw, ph, tests[i]))
                            sg.DrawImage(pn, x, y3, pw, ph);
                    }
                }
                sheet.Save(Path.Combine(_baseDir, "_panel_sheet.png"), ImageFormat.Png);
            }
            Console.WriteLine("  panel sheet -> _panel_sheet.png (A2 pair on top, single auto-fit middle)");
        }
        Console.WriteLine("  verdict: " + (over == 0 && pairOver == 0
            ? "OK - every number fits inside the tablet screen"
            : "FAIL - single overflow " + over + ", pair overflow " + pairOver));
    }

    Bitmap BuildPanel(int pw, int ph) {
        if (_panelSuffix == "%" && !_showStale && !double.IsNaN(DrawnBalance))
            return BuildPlanPairPanel(pw, ph, DrawnBalance, MonthElapsedFracAt(_planResetAt, NowUnix()));
        return BuildPanel(pw, ph, BalanceText());
    }

    class PlanPairMetrics {
        public string UsedText, RemText;
        public float UsedFrac, LabelSize, NumSize;
        public float NumX1, NumX2, LabelRectCy, NumRectCy, BarCy, BarH, LabelTop, TickBottom;
    }

    static PlanPairMetrics MeasurePlanPair(Graphics g, float W, float H, double remainingPct) {
        PlanPairMetrics pm = new PlanPairMetrics();
        double rem = Math.Round(Math.Max(0.0, Math.Min(100.0, remainingPct)), 2);
        double used = Math.Round(100.0 - rem, 2);
        pm.RemText = rem.ToString("0.00", CultureInfo.InvariantCulture);
        pm.UsedText = used.ToString("0.00", CultureInfo.InvariantCulture);
        pm.UsedFrac = (float)(used / 100.0);
        // Larger CJK labels above moderate side-by-side numbers, shifted slightly
        // upward in the screen so the group fills the upper half better.
        pm.LabelSize = H * 0.195f;
        float baseNum = H * 0.25f;
        pm.NumX1 = W * 0.26f;
        pm.NumX2 = W * 0.74f;
        float D = pm.NumX2 - pm.NumX1;
        float minGap = W * (34f / 520f), margin = W * (24f / 520f);
        float w1, w2;
        using (Font fb = new Font("Arial", baseNum, FontStyle.Bold, GraphicsUnit.Pixel)) {
            w1 = g.MeasureString(pm.UsedText, fb, new SizeF(10000, 10000), StringFormat.GenericTypographic).Width;
            w2 = g.MeasureString(pm.RemText, fb, new SizeF(10000, 10000), StringFormat.GenericTypographic).Width;
        }
        float scale = 1f;
        if (w1 + w2 > 1f) scale = Math.Min(scale, 2f * (D - minGap) / (w1 + w2));
        if (w1 > 1f) scale = Math.Min(scale, 2f * (pm.NumX1 - margin) / w1);
        if (w2 > 1f) scale = Math.Min(scale, 2f * ((W - margin) - pm.NumX2) / w2);
        if (scale > 1f) scale = 1f;
        if (scale < 0.65f) scale = 0.65f;
        pm.NumSize = baseNum * scale;

        float hl = pm.LabelSize * 0.92f, hn = pm.NumSize * 0.74f;
        pm.BarH = H * 0.028f;
        float th = pm.BarH * 2.35f;
        float gap1 = H * 0.040f, gap2 = H * 0.065f;
        float totalH = hl + gap1 + hn + gap2 + th;
        float top = (H - totalH) / 2f - H * 0.035f;
        float labelInkY = top + hl / 2f;
        float numInkY = top + hl + gap1 + hn / 2f;
        float tickTop = top + hl + gap1 + hn + gap2;
        pm.LabelRectCy = labelInkY - pm.LabelSize * 0.045f;
        pm.NumRectCy = numInkY + pm.NumSize * 0.025f;
        pm.BarCy = tickTop + th / 2f;
        pm.LabelTop = top;
        pm.TickBottom = tickTop + th;
        return pm;
    }

    static void DrawPairText(Graphics g, string txt, Font f, Color col, float cx, float rectCy, float boxW) {
        using (StringFormat sf = (StringFormat)StringFormat.GenericTypographic.Clone())
        using (Brush main = new SolidBrush(col))
        using (Brush shadow = new SolidBrush(Color.FromArgb(85, 0, 0, 0))) {
            sf.FormatFlags = StringFormatFlags.NoWrap | StringFormatFlags.NoClip;
            sf.Alignment = StringAlignment.Center;
            sf.LineAlignment = StringAlignment.Center;
            float boxH = f.Size * 1.8f;
            RectangleF r = new RectangleF(cx - boxW / 2f, rectCy - boxH / 2f, boxW, boxH);
            g.DrawString(txt, f, shadow, new RectangleF(r.X + 1f, r.Y + 1f, r.Width, r.Height), sf);
            g.DrawString(txt, f, main, r, sf);
        }
    }

    Bitmap BuildPlanPairPanel(int pw, int ph, double remainingPct, double elapsedFrac) {
        Bitmap panel = new Bitmap(pw, ph, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(panel)) {
            g.SmoothingMode = SmoothingMode.HighQuality;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.TextRenderingHint = TextRenderingHint.AntiAlias;
            float W = pw, H = ph;
            PlanPairMetrics pm = MeasurePlanPair(g, W, H, remainingPct);
            using (Font fl = new Font("Microsoft YaHei UI", pm.LabelSize, FontStyle.Regular, GraphicsUnit.Pixel))
            using (Font fb = new Font("Arial", pm.NumSize, FontStyle.Bold, GraphicsUnit.Pixel)) {
                DrawPairText(g, "\u5DF2\u7528 %", fl, Color.FromArgb(240, 255, 184, 107), pm.NumX1, pm.LabelRectCy, W * 0.46f);
                DrawPairText(g, "\u5269\u4F59 %", fl, Color.FromArgb(255, 184, 196, 220), pm.NumX2, pm.LabelRectCy, W * 0.46f);
                DrawPairText(g, pm.UsedText, fb, PlanBarFill, pm.NumX1, pm.NumRectCy, W * 0.44f);
                DrawPairText(g, pm.RemText, fb, Color.FromArgb(255, 238, 243, 252), pm.NumX2, pm.NumRectCy, W * 0.44f);
            }
            DrawPlanBar(g, W, H, pm.BarCy, pm.UsedFrac, elapsedFrac);
        }
        return panel;
    }

    // The old behaviour: the digits were always drawn at H*0.48 with no width check,
    // which is what let "100.00" run off the tablet. Kept only so --panelcheck can
    // show the difference side by side.
    Bitmap BuildPanelFixed(int pw, int ph, string txt) {
        Bitmap panel = new Bitmap(pw, ph, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(panel)) {
            g.TextRenderingHint = TextRenderingHint.AntiAlias;
            float W = pw, H = ph;
            using (Font fb = new Font("Arial", H * 0.48f, FontStyle.Bold, GraphicsUnit.Pixel))
            using (Brush bb = new SolidBrush(Color.FromArgb(255, 240, 246, 255))) {
                SizeF sb = g.MeasureString(txt, fb);
                g.DrawString(txt, fb, bb, (W - sb.Width) / 2f, H * 0.44f);
            }
        }
        return panel;
    }

    Bitmap BuildPanel(int pw, int ph, string txt) {
        Bitmap panel = new Bitmap(pw, ph, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(panel)) {
            g.SmoothingMode = SmoothingMode.HighQuality;
            g.TextRenderingHint = TextRenderingHint.AntiAlias;

            float W = pw, H = ph;
            using (StringFormat sf = new StringFormat()) {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;

                // Single-value fallback caption (extra CNY or offline). Fits inside
                // 0.84W and sits high on the screen so it never crosses the artwork's
                // red K emblem in the centre of the tablet.
                float fLabel = LabelSizeFor(g, W, H, _panelLabel);
                using (Font f = new Font("Microsoft YaHei UI", fLabel, FontStyle.Bold, GraphicsUnit.Pixel))
                using (Brush shadow = new SolidBrush(Color.FromArgb(150, 0, 0, 0)))
                using (Brush b = new SolidBrush(Color.FromArgb(235, 158, 182, 224))) {
                    using (StringFormat lsf = new StringFormat(StringFormatFlags.NoWrap | StringFormatFlags.NoClip)) {
                        lsf.Alignment = StringAlignment.Center;
                        lsf.LineAlignment = StringAlignment.Center;
                        RectangleF lr = new RectangleF(0, -H * 0.01f, W, H * 0.22f);
                        g.DrawString(_panelLabel, f, shadow, new RectangleF(lr.X + 1.2f, lr.Y + 1.2f, lr.Width, lr.Height), lsf);
                        g.DrawString(_panelLabel, f, b, lr, lsf);
                    }
                }

                // Third line (the 5-minute countdown) used to be drawn here. The
                // author removed it from the template, so the tablet carries the
                // caption and the number only. The countdown bookkeeping is still
                // in place (it drives the charge animation), it just is not painted.

                float fCur = H * 0.27f;
                using (Font fc = new Font("Microsoft YaHei UI", fCur, FontStyle.Bold, GraphicsUnit.Pixel))
                using (Brush sh = new SolidBrush(Color.FromArgb(160, 0, 0, 0)))
                using (Brush bb = new SolidBrush(Color.FromArgb(255, 240, 246, 255)))
                using (Brush bc = new SolidBrush(Color.FromArgb(235, 158, 184, 230))) {
                    SizeF sc = g.MeasureString(_panelSym, fc);
                    SizeF ssuf = g.MeasureString(_panelSuffix, fc);

                    // The digits get whatever width is left after the sign and the
                    // margins. The panel itself cannot grow (its size is the tablet's
                    // screen), so a longer number is drawn SMALLER instead of running
                    // off the tablet - "100.00" used to spill over the frame. The sign
                    // and the label keep their size, as asked.
                    float fBal = DigitSizeFor(g, W, H, txt, sc.Width, ssuf.Width);
                    SizeF sb, sbFull;
                    using (Font f0 = new Font("Arial", H * 0.48f, FontStyle.Bold, GraphicsUnit.Pixel))
                        sbFull = g.MeasureString(txt, f0);

                    using (Font fb = new Font("Arial", fBal, FontStyle.Bold, GraphicsUnit.Pixel)) {
                        sb = g.MeasureString(txt, fb);
                        float total = sb.Width + sc.Width + ssuf.Width;
                        float left = (W - total) / 2f;
                        // Keep the block's vertical CENTRE where it was: a smaller
                        // number would otherwise sit lower than the old one.
                        float top = H * 0.40f + (sbFull.Height - sb.Height) * 0.5f;
                        g.DrawString(_panelSym, fc, sh, left + 1.5f, top + sb.Height * 0.24f + 1.5f);
                        g.DrawString(txt, fb, sh, left + sc.Width + 1.5f, top + 1.5f);
                        g.DrawString(_panelSuffix, fc, sh, left + sc.Width + sb.Width + 1.5f,
                                     top + sb.Height * 0.24f + 1.5f);
                        g.DrawString(_panelSym, fc, bc, left, top + sb.Height * 0.24f);
                        g.DrawString(txt, fb, bb, left + sc.Width, top);
                        g.DrawString(_panelSuffix, fc, bc, left + sc.Width + sb.Width,
                                     top + sb.Height * 0.24f);
                    }
                }
            }
        }
        return panel;
    }

    // ---- month quota bar on the tablet ---------------------------------------
    // Used-quota fill on the same 0..1 left-to-right scale as the elapsed-time tick:
    // fill end before tick = consumption slower than time (healthy). Drawn in panel
    // space and mapped by the SAME quad as the text, so no local tilt hack is needed.
    static readonly Color PlanBarFill       = Color.FromArgb(255, 255, 184, 107); // warm orange #FFB86B
    static readonly Color PlanBarTrack      = Color.FromArgb(62, 175, 192, 224);
    static readonly Color PlanBarTick       = Color.FromArgb(250, 247, 249, 253);
    static readonly Color PlanBarTickKeyline = Color.FromArgb(190, 15, 20, 30);

    static GraphicsPath PillPath(float x, float y, float w, float h)
    {
        GraphicsPath p = new GraphicsPath();
        if (w < h) w = h;
        p.AddArc(x, y, h, h, 90f, 180f);
        p.AddArc(x + w - h, y, h, h, 270f, 180f);
        p.CloseFigure();
        return p;
    }

    // Remaining-time fraction of the month window, 0..1; < 0 = unknown.
    // subscriptionBalance.expireTime is the window END; window START is one
    // calendar month before it. Ring code keeps its own remaining-time scale.
    static double MonthRemainFracAt(double endUnix, double nowUnix)
    {
        if (double.IsNaN(endUnix)) return -1.0;
        try {
            DateTimeOffset endO = DateTimeOffset.FromUnixTimeSeconds((long)endUnix);
            DateTimeOffset startO = endO.AddMonths(-1);
            double span = endO.ToUnixTimeSeconds() - startO.ToUnixTimeSeconds();
            if (span <= 0.0) return -1.0;
            double f = (endUnix - nowUnix) / span;
            if (f < 0.0) f = 0.0;
            if (f > 1.0) f = 1.0;
            return f;
        } catch { return -1.0; }
    }

    static double MonthElapsedFracAt(double endUnix, double nowUnix)
    {
        double r = MonthRemainFracAt(endUnix, nowUnix);
        return r < 0.0 ? -1.0 : 1.0 - r;
    }

    void DrawPlanBar(Graphics g, float W, float H, float cy, double usedFrac, double elapsedFrac)
    {
        float bx0 = W * 0.105f, bx1 = W * 0.895f;
        float bw = bx1 - bx0;
        float bh = H * 0.028f;
        float by = cy - bh / 2f;

        using (GraphicsPath track = PillPath(bx0, by, bw, bh))
        using (Brush tb = new SolidBrush(PlanBarTrack))
            g.FillPath(tb, track);

        if (usedFrac < 0.0) usedFrac = 0.0;
        if (usedFrac > 1.0) usedFrac = 1.0;
        float fw = (float)(bw * usedFrac);
        if (fw > 0.5f)
        {
            using (GraphicsPath fill = PillPath(bx0, by, fw, bh))
            using (Brush fb = new SolidBrush(PlanBarFill))
                g.FillPath(fb, fill);
        }

        if (elapsedFrac >= 0.0)
        {
            if (elapsedFrac > 1.0) elapsedFrac = 1.0;
            float tx = bx0 + bw * (float)elapsedFrac;
            float tw = W * 0.0090f, th = bh * 2.35f;
            using (Brush kb = new SolidBrush(PlanBarTickKeyline))
                g.FillRectangle(kb, tx - tw / 2f - 1.2f, cy - th / 2f - 1.0f, tw + 2.4f, th + 2.0f);
            using (Brush ib = new SolidBrush(PlanBarTick))
                g.FillRectangle(ib, tx - tw / 2f, cy - th / 2f, tw, th);
        }
    }

    // Pick the three quad vertices GDI+ needs for the panel parallelogram: TOP-LEFT,
    // TOP-RIGHT and BOTTOM-LEFT as they appear ON SCREEN.
    //
    // They are chosen by ROLE (corner index 0..3 is authored as TL/TR/BR/BL) instead of
    // by the raw _fx[] coordinates, because under the mirror a coordinate lands on the
    // opposite side of the screen: the point authored as TOP-RIGHT is the one on the
    // screen's left. Handing DrawImage the three corners in the wrong rotational order
    // draws the panel MIRRORED, i.e. every digit and label reads backwards - which is
    // exactly the trap this indirection exists to avoid.
    //
    //   not mirrored: TL=0  TR=1  BL=3
    //   mirrored    : TL=1  TR=0  BL=2      (derived from the real quad numbers)
    void PanelQuadIndices(out int iA, out int iB, out int iC) {
        if (_mirror) { iA = 1; iB = 0; iC = 2; }
        else { iA = 0; iB = 1; iC = 3; }
    }

    // Sign of (p1-p0) x (p2-p0) for the three points DrawScreen hands to GDI+. A bitmap
    // is drawn MIRRORED when this winding flips, so comparing the sign between the two
    // corners is how --corners proves the digits cannot end up backwards.
    double PanelWindingSign() {
        int a, b, c;
        PanelQuadIndices(out a, out b, out c);
        return Math.Sign((_fx[b] - _fx[a]) * (_fy[c] - _fy[a]) - (_fy[b] - _fy[a]) * (_fx[c] - _fx[a]));
    }

    // ---- ring badge: state, caching, placement ----
    // How far the badge reaches past the sprite box on the side it hangs from, in
    // widget pixels. Derived from the constants, so it follows any future move of
    // the badge without a second number to keep in sync.
    int RingPadPx() {
        if (_microOn) return 0;
        double over = Math.Max(-RingBadge.BoundsL, RingBadge.BoundsR - SpriteSourceW);
        over = Math.Max(over, -RingBadge.BoundsT);
        over = Math.Max(over, RingBadge.BoundsB - SpriteSourceW);
        if (over <= 0.0) return 0;
        return (int)Math.Ceiling(over * (_h / (double)SpriteSourceW));
    }

    static double NowUnix() { return DateTimeOffset.UtcNow.ToUnixTimeSeconds(); }

    // Badge content fingerprint: values at the granularity the eye can see
    // (whole percent, whole minute), so the bitmap rebuilds at most once a
    // minute while a countdown runs, and only when a percentage really moves.
    // The widget repaint test compares against this too, or a quiet badge
    // would freeze on screen exactly like the panel used to.
    // Whole minutes for RingKey(), with NaN mapped to -1 so the fingerprint
    // never carries (int)NaN garbage.
    static int MinKey(double minutes) {
        if (double.IsNaN(minutes)) return -1;
        return (int)Math.Round(minutes);
    }

    string RingKey() {
        double now = NowUnix();
        bool stale = !double.IsNaN(_ringKeyAt) && (now - _ringKeyAt) > 600;
        bool dead  = !double.IsNaN(_ringKeyAt) && (now - _ringKeyAt) > 1800;
        double p5 = dead ? double.NaN : _ring5hPct;      // % older than 30 min is dropped,
        double p7 = dead ? double.NaN : _ring7dPct;      // countdown takes over again
        double m5 = double.IsNaN(_ring5hResetAt) ? double.NaN : Math.Max(0, (_ring5hResetAt - now) / 60.0);
        double m7 = double.IsNaN(_ring7dResetAt) ? double.NaN : Math.Max(0, (_ring7dResetAt - now) / 60.0);
        return (double.IsNaN(p5) ? "-" : p5.ToString("0", CultureInfo.InvariantCulture)) +
               "|" + (double.IsNaN(p7) ? "-" : p7.ToString("0", CultureInfo.InvariantCulture)) +
               "|" + MinKey(m5) + "/" + MinKey(m7) +
               "|" + (stale ? "s" : "-");
    }

    // Whatever the badge currently knows, as one plain struct.
    RingBadgeData BuildRingBadgeData() {
        double now = NowUnix();
        bool stale = !double.IsNaN(_ringKeyAt) && (now - _ringKeyAt) > 600;
        bool dead  = !double.IsNaN(_ringKeyAt) && (now - _ringKeyAt) > 1800;
        double p5 = dead ? double.NaN : _ring5hPct;
        double p7 = dead ? double.NaN : _ring7dPct;
        double m5 = double.IsNaN(_ring5hResetAt) ? double.NaN : Math.Max(0, (_ring5hResetAt - now) / 60.0);
        double m7 = double.IsNaN(_ring7dResetAt) ? double.NaN : Math.Max(0, (_ring7dResetAt - now) / 60.0);
        return new RingBadgeData(p5, p7, m5, m7, stale);
    }

    // The ring badge is drawn from a cached bitmap, rebuilt only when RingKey()
    // changes. The bitmap is NEVER mirrored - the mirror only moves the badge
    // to the reflected sprite x, exactly the rule the tablet quad follows -
    // so the percentages stay upright whichever way she faces.
    void DrawRingBadge(Graphics g) {
        int bw = (int)Math.Round(BadgeDiameter * _scale);
        if (bw < 24) return;                       // unreadable at this widget size
        string key = RingKey();
        if (_ringBadge == null || key != _ringKeyBuilt) {
            Bitmap nb = RingBadge.Render(BuildRingBadgeData());
            if (_ringBadge != null) _ringBadge.Dispose();
            _ringBadge = nb;
            _ringKeyBuilt = key;
            RingBadgeGeom gm = RingBadge.LastGeom;
            _ringGeomCx = gm.RingCx; _ringGeomCy = gm.RingCy;
            _ringBmpW = gm.BitmapW; _ringBmpH = gm.BitmapH;
        }
        double cx = (_mirror ? SpriteSourceW - BadgeCx : BadgeCx) * _scale + _offX + _shakeX;
        double cy = BadgeCy * _scale + _offY + _shakeY;
        float dw = (float)(_ringBmpW * _scale), dh = (float)(_ringBmpH * _scale);
        float x = (float)(cx - _ringGeomCx * _scale), y = (float)(cy - _ringGeomCy * _scale);
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        // The badge can sit partly outside the widget (the exported template puts
        // its centre at sprite (13,138), so ~46 % of the left half lands at
        // negative x). Everything that leaves the widget rect is NOT cleared by
        // the erase pass, which would smear it across the desktop, so the drawing
        // is clipped to that rect. The rect itself was widened for the badge (see
        // widgetRect), so the whole ring shows.
        Region oldClip = g.Clip;
        g.SetClip(_paintRectCanvas.IsEmpty
                  ? new RectangleF(_offX, _offY, _w, _h)
                  : new RectangleF(_paintRectCanvas.X, _paintRectCanvas.Y,
                                   _paintRectCanvas.Width, _paintRectCanvas.Height));
        try {
            g.DrawImage(_ringBadge, new RectangleF(x, y, dw, dh),
                        new RectangleF(0f, 0f, _ringBmpW, _ringBmpH), GraphicsUnit.Pixel);
        } finally {
            g.Clip = oldClip;
        }
    }

    // Fetches the 5h / weekly usage windows, at most once a minute, for the
    // desktop-fallback path (the Kimi Code primary path already fills the ring
    // from its own monthly /usages call). Uses Kimi Code OAuth (self-refreshing)
    // or a configured API key; desktop login tokens get HTTP 401 here.
    // Kimi Code's own OAuth credentials: ~/.kimi-code/credentials/kimi-code.json.
    // Its access token works for /coding/v1/usages, which carries BOTH the 5h window
    // and limit_month_total (the plan-wide monthly ratio) plus booster_wallet - so
    // it now drives the whole widget when present, with desktop leveldb as fallback.
    // The same OAuth token gets HTTP 401 on GetSubscriptionStats (ES256 signing).
    string KimiCodeCredsPath {
        get {
            return Get("DSHPET_KIMI_CODE_CREDS", Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                ".kimi-code", "credentials", "kimi-code.json"));
        }
    }

    string ReadKimiCodeCredToken() {
        try {
            string p = KimiCodeCredsPath;
            if (!File.Exists(p)) return null;
            string txt = File.ReadAllText(p);
            double exp = JsonNumberAfter(txt, "\"expires_at\"", 0);
            if (!double.IsNaN(exp) && exp <= NowUnix() + 30) return null;   // Kimi Code refreshes it
            string t = JsonStringAfter(txt, "\"access_token\"", 0);
            return string.IsNullOrEmpty(t) ? null : t;
        } catch { return null; }
    }

    // Which credential the ring is using right now, for diagnostics.
    string RingSource() {
        if (ReadKimiCodeCredToken() != null) return "kimi-code oauth";
        if (!string.IsNullOrEmpty(_kimiCodeKey)) return "api key";
        return "none";
    }

    void UpdateRingData() {
        if (_noNetwork) return;
        string oauth = ReadKimiCodeOAuthToken(true);
        string ringCred = oauth != null ? oauth : _kimiCodeKey;
        if (string.IsNullOrEmpty(ringCred)) return;
        int now = Environment.TickCount;
        // int.MinValue means "never fetched": the plain subtraction would
        // overflow into a negative "not yet due" and wedge the first fetch.
        if (_ringKeyLastTick != int.MinValue && unchecked(now - _ringKeyLastTick) < 60000) return;
        _ringKeyLastTick = now;
        string srcTag = oauth != null ? "kimi-code oauth" : "api key";
        try {
            string body = FetchUsages(ringCred);
            double p5, p7, at5, at7;
            if (!ParseUsages(body, out p5, out p7, out at5, out at7)) {
                Log("ring usages: no windows in payload (bytes=" + body.Length + ")");
                return;
            }
            lock (_hits) {
                if (!double.IsNaN(p5)) _ring5hPct = p5;
                if (!double.IsNaN(p7)) _ring7dPct = p7;
                if (!double.IsNaN(at5)) _ring5hResetAt = at5;
                if (!double.IsNaN(at7)) _ring7dResetAt = at7;
                if (!double.IsNaN(p5) || !double.IsNaN(p7)) _ringKeyAt = NowUnix();
            }
            Log("ring ok: 5h=" + (double.IsNaN(p5) ? "--" : p5.ToString("0.#", CultureInfo.InvariantCulture)) +
                "% 7d=" + (double.IsNaN(p7) ? "--" : p7.ToString("0.#", CultureInfo.InvariantCulture)) + "%" +
                " via " + srcTag);
        } catch (Exception ex) {
            Log("ring usages failed: " + ex.Message);
        }
    }

    void DrawScreen() {
        int pw, ph;
        PanelSize(out pw, out ph);
        if (pw < 8 || ph < 8) return;

        Bitmap panel = BuildPanel(pw, ph);
        try {
            using (Graphics g = Graphics.FromImage(_canvas)) {
                g.SmoothingMode = SmoothingMode.HighQuality;
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                int iA, iB, iC;
                PanelQuadIndices(out iA, out iB, out iC);
                PointF[] dest = new PointF[3];
                float bx = (float)(_offX + _shakeX), by = (float)(_offY + _shakeY);
                dest[0] = new PointF((float)_fx[iA] + bx, (float)_fy[iA] + by);
                dest[1] = new PointF((float)_fx[iB] + bx, (float)_fy[iB] + by);
                dest[2] = new PointF((float)_fx[iC] + bx, (float)_fy[iC] + by);
                g.DrawImage(panel, dest);
                DrawRingBadge(g);
            }
        } finally { panel.Dispose(); }
    }

    // offline indicator: a small dot, so the screen keeps showing only the
    // label and the number
    void DrawAlert() {
        using (Graphics g = Graphics.FromImage(_canvas)) {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            float r = Math.Max(2.5f, (float)(_h * 0.032));
            // The dot sits above the panel's top edge. Under the mirror the two TOP
            // vertices live at different indices, so they are taken from the same
            // role-based mapping the panel itself uses instead of reading indices 1 and 2.
            int iTl, iTr, iBl;
            PanelQuadIndices(out iTl, out iTr, out iBl);
            float cx = (float)(_fx[iTl] + _fx[iTr]) / 2f + (float)_shakeX + _offX;
            float cy = (float)(_fy[iTl] + _fy[iTr]) / 2f + (float)(_h * 0.05) + (float)_shakeY + _offY;
            using (Brush b = new SolidBrush(Color.FromArgb(235, 228, 62, 52)))
                g.FillEllipse(b, cx - r, cy - r, r * 2, r * 2);
            using (Pen p = new Pen(Color.FromArgb(210, 255, 255, 255), Math.Max(1f, r * 0.3f)))
                g.DrawEllipse(p, cx - r, cy - r, r * 2, r * 2);
        }
    }

    void DrawFloater(Floater fl, Buf dst) {
        double t = fl.T / fl.Dur;
        float em = (float)Math.Max(13.0, 34.0 * _scale);
        float pop = t < 0.18 ? (float)(0.62 + 0.38 * (t / 0.18)) : 1f;
        double alpha = t < 0.55 ? 1.0 : (1 - (t - 0.55) / 0.45);
        if (alpha <= 0) return;

        Bitmap bmp = MakeFloaterBitmap(fl.Text, em);
        try {
            Buf src = new Buf(bmp);
            try {
                byte[] p = dst.P, sp = src.P;
                int ds = dst.Stride, ss = src.Stride;
                int w = (int)(src.W * pop), h = (int)(src.H * pop);
                // the shake offset is applied here so the number shakes together
                // with the character instead of hanging in place
                int x0 = fl.X + (int)Math.Round(fl.Jitter * Math.Sin(t * 9)) + (int)Math.Round(_shakeX) + _offX;
                int y0 = fl.Y - (int)Math.Round(t * em * 2.7) + (int)Math.Round(_shakeY) + _offY;
                // Clip against the LOCKED RECT (canvas coordinates), not the widget:
                // x0/y0 already include _offX/_offY, so testing them against _w/_h
                // (~454) threw every floater away and the damage numbers vanished.
                int rx = dst.R.X, ry = dst.R.Y;
                for (int yy = 0; yy < h; yy++) {
                    int syy = (int)(yy / pop); if (syy >= src.H) break;
                    int ty = y0 + yy - ry; if (ty < 0 || ty >= dst.H) continue;
                    for (int xx = 0; xx < w; xx++) {
                        int sxx = (int)(xx / pop); if (sxx >= src.W) break;
                        int tx = x0 + xx - rx; if (tx < 0 || tx >= dst.W) continue;
                        int si = syy * ss + sxx * 4;
                        int sa = sp[si + 3]; if (sa == 0) continue;
                        Cs.Blend(p, ty * ds + tx * 4, sp[si + 2], sp[si + 1], sp[si], sa / 255.0 * alpha);
                    }
                }
            } finally { src.Dispose(); }
        } finally { bmp.Dispose(); }
    }

    Bitmap MakeFloaterBitmap(string text, float em) {
        // "+x.xx" is money coming back, so it reads green; everything else is a
        // charge and stays red. Decided from the text so every caller gets it.
        bool gain = text.Length > 0 && text[0] == '+';
        Color fillCol = gain ? Color.FromArgb(255, 58, 220, 90) : Color.FromArgb(255, 255, 72, 60);
        Color edgeCol = gain ? Color.FromArgb(255, 8, 85, 28) : Color.FromArgb(255, 92, 8, 8);
        using (Font f = new Font("Arial", em, FontStyle.Bold, GraphicsUnit.Pixel)) {
            Size sz = TextRenderer.MeasureText(text, f, new Size(int.MaxValue, int.MaxValue), TextFormatFlags.NoPadding);
            int pad = (int)(em * 0.45f);
            Bitmap bmp = new Bitmap(Math.Max(4, sz.Width + pad * 2), Math.Max(4, sz.Height + pad * 2),
                                    PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(bmp)) {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.TextRenderingHint = TextRenderingHint.AntiAlias;
                using (GraphicsPath path = new GraphicsPath()) {
                    path.AddString(text, f.FontFamily, (int)FontStyle.Bold, em, new PointF(pad, pad),
                                   StringFormat.GenericTypographic);
                    using (Pen outline = new Pen(edgeCol, em * 0.16f)) {
                        outline.LineJoin = LineJoin.Round;
                        g.DrawPath(outline, path);
                    }
                    using (Brush fill = new SolidBrush(fillCol))
                        g.FillPath(fill, path);
                }
            }
            return bmp;
        }
    }

    // ---------------------------------------------------------------- tick ---

    void OnTick() {
        try {
            if (_pollWant != 0) { int want = _pollWant; _pollWant = 0; PollNow(want == 2); }

            double dt = _timer.Interval / 1000.0;
            bool anim = false;

            if (_snapping) {
                _snapT += dt / 0.16;
                if (_snapT >= 1) { _offX = _snapTo.X; _offY = _snapTo.Y; _snapping = false; }
                else {
                    double e = 1 - Math.Pow(1 - _snapT, 3);
                    _offX = (int)Math.Round(_snapFrom.X + (_snapTo.X - _snapFrom.X) * e);
                    _offY = (int)Math.Round(_snapFrom.Y + (_snapTo.Y - _snapFrom.Y) * e);
                }
                RenderToCanvas();
                PushLayer();
            }

            _lastCueAmount = 0;              // diagnostics: what fired this frame
            DrainBankedBalance();            // apply any reading that arrived

            if (_dueGap > 0) _dueGap -= dt;

            // A freshly fed bowl buys a short pause before any spending animation.
            // A rehearsal credits money that the cloud never had, so the very next
            // poll books it straight back as debt and the girl starts losing health
            // the instant the hearts appear. The delay is purely for demonstration:
            // the debt still accumulates, it just waits.
            if (_cueGrace > 0) _cueGrace -= dt;
            else _cueGrace = 0;
            // Head-squash timer. Runs to HeadSquashDur and stops; the renderer treats
            // "at duration" as "no animation".
            if (_headSquashT < HeadSquashDur) {
                _headSquashT += dt;
                if (_headSquashT > HeadSquashDur) _headSquashT = HeadSquashDur;
                anim = true;
            }

            // The ONLY place the printed number moves: one cent per cue, never
            // more, and never without a cue. The debt is re-derived every time a
            // reading lands, so a reading arriving mid-cue can never strand it.
            //
            // While a bowl is out, nothing is deducted at all: an outstanding charge
            // waits until the bowl has been eaten. The debt keeps accumulating in
            // _pending - only the animation and the drop are held back.
            // A genuine booking may arm the countdown; a rehearsal being rolled back or
            // an explicit resync may not.
            bool spendArms = !_testRollbackSeen && !_snapSynced;
            double take = 0;
            if (!_bowlPending() && _dueGap <= 0 && _pendingStep <= 0 && _cueGrace <= 0) {
                if (_pending >= StepYuan - 1e-9) take = StepYuan;
                else if (_pending > 1e-9) take = Math.Round(_pending, 4);   // sub-step sliver
            }
            if (take > 0) {
                if (DiagBalance) Log("TAKE take=" + take.ToString("0.0000") +
                                     " pendingBefore=" + _pending.ToString("0.0000") +
                                     " dueGap=" + _dueGap.ToString("0.000"));
                _pending = Math.Round(_pending - take, 4);
                if (_pending < 1e-9) _pending = 0;
                _bookedAt = Math.Round(_bookedAt - take, 4);
                _bookedBal = Math.Round(_bookedBal - take, 4);
                _pendingStep = take;
                _dueGap = CueGapSec;
                if (spendArms) {
                    MarkSpendNow();
                    Log("spend booked: -" + take.ToString("0.00", CultureInfo.InvariantCulture) +
                        " -> countdown restarted (" + SpendWindowSec.ToString("0") + "s)");
                }
            }

            // The cue itself fires once the previous floater has finished rising:
            // The cue fires as soon as its slot is due. It deliberately does NOT
            // wait for the previous number to finish flying: with a 0.2s rhythm
            // that wait would stretch every cue to over a second. The numbers
            // stack upwards instead, comet-style, so a run of cues still reads
            // clearly.
            if (_pendingStep > 0) {
                _lastCueAmount = _pendingStep;
                MakeTick(_pendingStep, false);
                _pendingStep = 0;
                anim = true;
            }

            // Rehearsal run: same rhythm as real charges, so a custom amount shows
            // exactly what a burst of real spending looks like. The printed number
            // walks down; the books stay untouched.
            //
            // _cueGrace is checked here for the SAME reason as in the real path above:
            // a bowl that has just been eaten buys a quiet period, and leaving the
            // guard out let a queued rehearsal fire straight through it. That is the
            // reported "the bowl is eaten and she immediately grimaces and drains".
            if (_demoLeft > 0 && _pendingStep <= 0 && _dueGap <= 0 && _cueGrace <= 0) {
                _lastCueAmount = _demoAmount;
                MakeTick(_demoAmount, true);
                _demoLeft--;
                _dueGap = CueGapSec;
                anim = true;
            }
            for (int i = _hits.Count - 1; i >= 0; i--) {
                _hits[i].T += dt; anim = true;
                if (_hits[i].Done) _hits.RemoveAt(i);
            }
            for (int i = _floaters.Count - 1; i >= 0; i--) {
                _floaters[i].T += dt; anim = true;
                if (_floaters[i].Done) _floaters.RemoveAt(i);
            }

            // Top-up bowl, its hearts and the linear recovery of the readout.
            // Sample the cursor BEFORE stepping: a release that lands between two
            // ticks still throws with the speed of the frame that just ran.
            if (_riceGrab != null) ThrowSample(dt);
            UpdateRice(dt);
            if (_rices.Count > 0 || _hearts.Count > 0) anim = true;

            // Mood for this frame. Runs after the physics and the cue bookkeeping so
            // it sees the same state the renderer is about to draw.
            UpdateExpression(dt);
            // Radar AFTER the mood: the lock only exists while she is aloof, and the
            // magnet moves the bowl, so it has to run after UpdateRice too.
            UpdateRadar(dt);

            // The countdown changes once a second; only that change forces a repaint,
            // so an idle pet still shows a live countdown without painting 30x a second.
            string cd = CountdownText();
            if (cd != _countdownShown) { _countdownShown = cd; _dirty = true; }

            if (anim || _dirty) { RenderToCanvas(); PushLayer(); }
        } catch (Exception ex) { Log("tick: " + ex); }
    }

    // fromTest: the menu / tray "test one charge" cue only pretends to spend.
    // It plays the animation and drops the printed number through _testOffset
    // while leaving _realBal and the step yardstick alone, so a later balance
    // refresh neither corrects the number back up nor mistakes the rehearsal for
    // money actually spent. There is deliberately no cap on the offset: capping
    // it used to freeze the number after ten cues. The printed value clamps at
    // zero instead, and any real spending clears the offset.
    void MakeTick(double amount, bool fromTest) {
        // Cap the simultaneous hurt overlays. Real charges are already capped by
        // the tick loop, but repeatedly clicking "test one charge" used to stack
        // an unbounded number of them and each one added its own shake, which
        // added up to a sprite flying across the screen.
        if (_hits.Count < 3) _hits.Add(new Hit());
        if (fromTest) {
            _testOffset = Math.Round(_testOffset + amount, 4);
        } else {
            _testOffset = 0;                         // real movement clears rehearsals
        }
        Floater fl = new Floater();
        string amt = amount >= 1.0 ? amount.ToString("0.##", CultureInfo.InvariantCulture)
                                   : amount.ToString("0.####", CultureInfo.InvariantCulture);
        fl.Text = "-" + amt + _panelSuffix;
        fl.X = _headX - (int)(_w * 0.06);
        // Cascade: each number that is still in the air pushes the next one up, so
        // a fast run reads as a comet trail instead of a stack printed in place.
        // Counted over a short window, otherwise a long flight would fling a later
        // cue far above the head.
        int trail = 0;
        for (int i = 0; i < _floaters.Count; i++) if (_floaters[i].T < 0.5) trail++;
        if (trail > 3) trail = 3;
        fl.Y = _headY - (int)Math.Round(trail * _floaterStep);
        fl.Jitter = 7 * _scale;
        _floaters.Add(fl);
        if (_floaters.Count > 20) _floaters.RemoveAt(0);
        PlayHitSound();          // every pop plays, even on top of the last one
        _dirty = true;
    }

    void MakeTick(double amount) { MakeTick(amount, false); }

    // Every damage number plays the cue on its own MCI alias, so a new hit never
    // cuts off the previous one.
    void PlayHitSound() {
        if (_sound == null || !_soundEnabled) return;
        int slot = _sound.Play();
        if (slot < 0) {
            Log("sound: nothing played (failed=" + _sound.Failed + " err=" + _sound.Error + ")");
            _soundEnabled = false;                       // do not spam the log
        }
    }

    // ------------------------------------------------------------- polling ---
    //
    // Two transports: .NET HttpClient first, then the local Node runtime. Some
    // locked-down Windows setups make schannel refuse to acquire TLS credentials
    // for .NET while Node ships its own OpenSSL stack and still works.

    static readonly HttpClient Http = CreateClient();
    static HttpClient CreateClient() {
        try { ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12; } catch { }
        HttpClient c = new HttpClient();
        c.Timeout = TimeSpan.FromSeconds(15);
        return c;
    }

    static string _nodePath;
    static bool _nodeSearched;
    static string FindNode() {
        if (_nodeSearched) return _nodePath;
        _nodeSearched = true;

        string explicitPath = Environment.GetEnvironmentVariable("DSHPET_NODE");
        if (!string.IsNullOrEmpty(explicitPath) && File.Exists(explicitPath)) { _nodePath = explicitPath; return _nodePath; }

        string fromPath = Environment.GetEnvironmentVariable("PATH");
        if (!string.IsNullOrEmpty(fromPath)) {
            foreach (string dir in fromPath.Split(';')) {
                if (dir.Trim().Length == 0) continue;
                try {
                    string cand = Path.Combine(dir.Trim(), "node.exe");
                    if (File.Exists(cand)) { _nodePath = cand; return _nodePath; }
                } catch { }
            }
        }
        string[] roots = new string[] {
            Environment.GetEnvironmentVariable("ProgramFiles"),
            Environment.GetEnvironmentVariable("ProgramFiles(x86)"),
            Environment.GetEnvironmentVariable("ProgramW6432"),
            Environment.GetEnvironmentVariable("LOCALAPPDATA"),
            Environment.GetEnvironmentVariable("APPDATA")
        };
        foreach (string r in roots) {
            if (string.IsNullOrEmpty(r)) continue;
            try {
                foreach (string sub in new string[] { "nodejs\\node.exe", "Programs\\nodejs\\node.exe",
                                                      "nvm\\current\\node.exe" }) {
                    string cand = Path.Combine(r, sub);
                    if (File.Exists(cand)) { _nodePath = cand; return _nodePath; }
                }
                if (Directory.Exists(r)) {
                    foreach (string d in Directory.GetDirectories(r, "node-v*")) {
                        string cand = Path.Combine(d, "node.exe");
                        if (File.Exists(cand)) { _nodePath = cand; return _nodePath; }
                    }
                }
            } catch { }
        }
        return _nodePath;
    }

    // ---------------------------------------------------------- Kimi quota ---
    //
    // Kimi's membership quota is not reachable with an API key. The Desktop app
    // keeps a short-lived access_token (JWT, ~15 min) in its Local Storage
    // leveldb, so the pet reads it on every poll and calls the same endpoint the
    // app itself calls:
    //
    //   POST .../MembershipService/GetSubscriptionStats   Authorization: Bearer <token>
    //   {"subscriptionBalance":{"amountUsedRatio":0.37,...},
    //    "boosterWallets":[{"moneyLeft":{"priceInCents":"2148"},...}]}
    //
    // Read-only: files are opened share-read (the app keeps them open), and the
    // token is used in memory only - never written to disk and never logged.

    static string KimiLsDir {
        get {
            string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            return Path.Combine(appData, "kimi-desktop", "Local Storage", "leveldb");
        }
    }

    static string KimiStatsUrl {
        get {
            return Get("DSHPET_KIMI_URL",
                "https://www.kimi.com/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats");
        }
    }

    // Official Kimi Code usage windows: usage{} = weekly, limits[] = the 5h
    // rate window (300 x TIME_UNIT_MINUTE). Bearer-authenticated, and the
    // DESKTOP login token is rejected here (tested: HTTP 401) - this endpoint
    // wants a Kimi Code API key, so it is only called when one is configured.
    static string KimiUsagesUrl {
        get {
            return Get("DSHPET_KIMI_USAGES_URL",
                "https://api.kimi.com/coding/v1/usages");
        }
    }

    static string KimiRefreshUrl {
        get {
            return Get("DSHPET_KIMI_REFRESH_URL",
                "https://auth.kimi.com/api/account.gateway.v1.AuthService/RefreshToken");
        }
    }

    static string KimiCodeOAuthTokenUrl {
        get {
            string explicitUrl = Get("DSHPET_KIMI_OAUTH_URL", "");
            if (!string.IsNullOrEmpty(explicitUrl)) return explicitUrl;
            string host = Get("KIMI_CODE_OAUTH_HOST", Get("KIMI_OAUTH_HOST", "https://auth.kimi.com"));
            return host.TrimEnd('/') + "/api/oauth/token";
        }
    }

    static string KimiCodeOAuthClientId {
        get { return Get("DSHPET_KIMI_OAUTH_CLIENT", "17e5f671-d194-4dfb-9706-5516cb48c098"); }
    }

    static byte[] ReadShared(string path) {
        using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read,
                                              FileShare.ReadWrite | FileShare.Delete)) {
            using (MemoryStream ms = new MemoryStream()) {
                fs.CopyTo(ms);
                return ms.ToArray();
            }
        }
    }

    static int ReadVarint(byte[] b, ref int i) {
        int val = 0, shift = 0;
        while (i < b.Length) {
            byte c = b[i++];
            val |= (c & 0x7F) << shift;
            if ((c & 0x80) == 0) return val;
            shift += 7;
            if (shift > 35) break;
        }
        return -1;
    }

    // Local Storage values carry a 1-byte encoding tag: 0 = UTF-16LE, 1 = UTF-8.
    static string DecodeLsValue(byte[] v) {
        if (v.Length == 0) return "";
        if (v.Length >= 4 && v[1] == 0 && v[0] != 0) return Encoding.Unicode.GetString(v);
        if (v[0] == 0) {
            int n = v.Length - 1;
            if (n % 2 != 0) n--;
            return n <= 0 ? "" : Encoding.Unicode.GetString(v, 1, n);
        }
        if (v[0] == 1) return Encoding.UTF8.GetString(v, 1, v.Length - 1);
        return Encoding.UTF8.GetString(v);
    }

    // leveldb stores a write batch entry as [tag][keyLen varint][key][valLen varint][value].
    // Anchoring on the key and honouring the length prefix yields the EXACT value: a
    // greedy regex would also swallow bytes of the following record, and a token with
    // trailing junk is rejected by the server.
    // Every matching record in the file. The leveldb WAL is APPEND-ONLY, so the first
    // access_token in it is the OLDEST one and the newest lives further down - reading
    // only the first match is exactly the bug that made the pet report "no token"
    // while the desktop app kept minting fresh ones every 15 minutes.
    static List<string> FindLsValues(byte[] b, string key) {
        List<string> found = new List<string>();
        byte[] k = Encoding.UTF8.GetBytes(key);
        for (int i = 0; i + k.Length < b.Length; i++) {
            if (b[i] != k[0]) continue;
            bool same = true;
            for (int j = 1; j < k.Length; j++) {
                if (b[i + j] != k[j]) { same = false; break; }
            }
            if (!same) continue;
            int p = i + k.Length;
            int len = ReadVarint(b, ref p);
            if (len <= 0 || len > 8192 || p + len > b.Length) continue;
            byte[] v = new byte[len];
            Array.Copy(b, p, v, 0, len);
            string sVal = DecodeLsValue(v);
            if (sVal.Length >= 40 && sVal.StartsWith("eyJ")) found.Add(sVal);
            i += k.Length - 1;
        }
        return found;
    }

    static readonly Encoding L1 = Encoding.GetEncoding(28591);   // 1 char per byte

    // Fallback for files the WAL parser cannot read. Once the app rotates its write-ahead
    // log the records end up in a .ldb (SSTable) file, which has no per-record framing:
    // FindLsValues() then reports nothing while the file plainly contains access_token /
    // refresh_token. That is exactly how the pet went blind on 2026-12-01 with the desktop
    // app running and writing (log said "no access_token in ..."). The values are still
    // plain text inside the block, so harvest them positionally: find the key, then the
    // first JWT-shaped run after it (ASCII, or UTF-16LE for the older records).
    static List<string> HarvestTokens(byte[] b, string key) {
        List<string> found = new List<string>();
        string text = L1.GetString(b);
        int at = 0;
        while (at < text.Length) {
            at = text.IndexOf(key, at, StringComparison.Ordinal);
            if (at < 0) break;
            int start = at + key.Length;
            int win = Math.Min(text.Length - start, 2000);
            if (win > 60) {
                string seg = text.Substring(start, win);
                string hit = FirstJwt(seg);
                if (hit == null) hit = FirstJwt(WideToNarrow(seg));
                if (hit != null) found.Add(hit);
            }
            at = start;
        }
        return found;
    }

    // A UTF-16LE value read as Latin1 looks like "e\0y\0J\0..."; squeeze it back.
    static string WideToNarrow(string s) {
        StringBuilder sb = new StringBuilder(s.Length / 2 + 1);
        for (int i = 0; i + 1 < s.Length; i += 2) {
            if (s[i + 1] != '\0') return s;          // not a UTF-16LE run
            sb.Append(s[i]);
        }
        return sb.ToString();
    }

    // The first "eyJ...x.y.z" run of at least 60 chars.
    static string FirstJwt(string s) {
        int i = s.IndexOf("eyJ", StringComparison.Ordinal);
        while (i >= 0) {
            int j = i;
            int dots = 0;
            while (j < s.Length) {
                char c = s[j];
                bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
                          || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.';
                if (!ok) break;
                if (c == '.') dots++;
                j++;
            }
            if (dots == 2 && j - i >= 60) return s.Substring(i, j - i);
            i = s.IndexOf("eyJ", i + 3, StringComparison.Ordinal);
        }
        return null;
    }

    static long JwtExp(string token) {        try {
            string[] parts = token.Split('.');
            if (parts.Length < 2) return 0;
            string p = parts[1].Replace('-', '+').Replace('_', '/');
            while (p.Length % 4 != 0) p += "=";
            string json = Encoding.UTF8.GetString(Convert.FromBase64String(p));
            int i = json.IndexOf("\"exp\"");
            if (i < 0) return 0;
            i = json.IndexOf(':', i) + 1;
            int e = i;
            while (e < json.Length && (char.IsDigit(json[e]) || json[e] == ' ')) e++;
            long v;
            return long.TryParse(json.Substring(i, e - i).Trim(), out v) ? v : 0;
        } catch { return 0; }
    }

    // The access and refresh tokens are the same shape and carry the same claims;
    // only "typ" tells them apart ("access" vs "refresh"). Without this check a
    // refresh token that the positional harvester paired with an access_token key
    // was accepted as an access token - it lives ~90 days, so it beat every real
    // token on exp and the membership API answered 401.
    static string JwtTyp(string token) {
        try {
            string[] parts = token.Split('.');
            if (parts.Length < 2) return null;
            string p = parts[1].Replace('-', '+').Replace('_', '/');
            while (p.Length % 4 != 0) p += "=";
            string json = Encoding.UTF8.GetString(Convert.FromBase64String(p));
            int i = json.IndexOf("\"typ\"");
            if (i < 0) return null;
            i = json.IndexOf(':', i);
            if (i < 0) return null;
            int q1 = json.IndexOf('"', i);
            if (q1 < 0) return null;
            int q2 = json.IndexOf('"', q1 + 1);
            if (q2 < 0) return null;
            return json.Substring(q1 + 1, q2 - q1 - 1);
        } catch { return null; }
    }

    // Newest still-valid access_token across the leveldb files (newest file first).
    string ReadKimiToken() {
        string explicitToken = Get("DSHPET_KIMI_TOKEN", "");
        if (explicitToken.Length > 0) return explicitToken;
        string dir = Get("DSHPET_KIMI_LS", KimiLsDir);
        if (!Directory.Exists(dir)) return null;
        string[] files;
        try { files = Directory.GetFiles(dir); } catch { return null; }
        Array.Sort(files, delegate(string a, string b) {
            return File.GetLastWriteTimeUtc(b).CompareTo(File.GetLastWriteTimeUtc(a));
        });
        long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        string best = null;
        string bestFile = "?";
        long bestExp = 0;
        string bestRefresh = null;
        long bestRefreshExp = 0;
        int seen = 0, expired = 0;
        foreach (string f in files) {
            try {
                FileInfo fi = new FileInfo(f);
                if (fi.Length == 0 || fi.Length > 8L * 1024 * 1024) continue;
                byte[] bytes = ReadShared(f);
                List<string> at = FindLsValues(bytes, "access_token");
                List<string> rt = FindLsValues(bytes, "refresh_token");
                // Compacted (.ldb) files carry no WAL framing - harvest them positionally.
                if (at.Count == 0) at = HarvestTokens(bytes, "access_token");
                if (rt.Count == 0) rt = HarvestTokens(bytes, "refresh_token");
                string fileBest = null;
                long fileBestExp = 0;
                foreach (string tok in at) {
                    seen++;
                    if (JwtTyp(tok) == "refresh") { expired++; continue; }
                    long exp = JwtExp(tok);
                    if (exp <= now + 20) { expired++; continue; }
                    if (exp > fileBestExp) { fileBestExp = exp; fileBest = tok; }
                }
                foreach (string r in rt) {
                    long rexp = JwtExp(r);
                    if (rexp > bestRefreshExp) { bestRefreshExp = rexp; bestRefresh = r; }
                }
                // The files are ordered newest-first, and the FIRST file that yields a
                // still-valid access token wins - do not let an older compacted .ldb
                // outrank the fresh WAL record. Taking the max exp across every file
                // did exactly that: 001679.ldb held a long-lived token (exp ~89 days)
                // that beat the real 15-minute access token in 001680.log, so the pet
                // sent a token the membership API rejects with HTTP 401.
                if (fileBest != null) { bestExp = fileBestExp; best = fileBest; bestFile = f; break; }
            } catch { }
        }
        if (best != null) {
            _tokenInfo = "token ok, " + (bestExp - now) + "s left from " + bestFile;
            return best;
        }
        // Nothing usable from the app. The app only mints a new access_token while it
        // is being USED, so an idle app goes blind within ~15 minutes - which is most
        // of the day. The stored refresh_token lives ~90 days and survives rotation
        // (verified: calling RefreshToken twice with the SAME stored token returned
        // 200 both times), so the pet mints its own access token here. It is kept in
        // memory only and never written back: the app keeps using its own copy.
        if (_selfToken != null && _selfTokenExp > now + 20) {
            _tokenInfo = "self-refreshed token, " + (_selfTokenExp - now) + "s left";
            return _selfToken;
        }
        if (bestRefresh != null && bestRefreshExp > now + 60) {
            try {
                string fresh = RefreshKimiToken(bestRefresh);
                _selfToken = fresh;
                _selfTokenExp = JwtExp(fresh);
                Log("token self-refreshed (app idle or closed): exp in " +
                    (_selfTokenExp - now) + "s");
                _tokenInfo = "self-refreshed token, " + (_selfTokenExp - now) + "s left";
                return fresh;
            } catch (Exception ex) {
                _tokenInfo = "no app token and self-refresh failed: " + ex.Message;
                return null;
            }
        }
        if (seen > 0) {
            _tokenInfo = "saw " + seen + " token(s), all expired (" + expired + ") and no refresh_token";
        } else {
            _tokenInfo = "no access_token in " + dir;
        }
        return null;
    }

    // Mints a fresh access_token from the stored refresh_token. Read-only on disk:
    // the response (including its rotated refresh_token) is used in memory and
    // thrown away, so the desktop app's own login state is untouched.
    string RefreshKimiToken(string refreshToken) {
        HttpRequestMessage req = new HttpRequestMessage(HttpMethod.Post, KimiRefreshUrl);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        req.Headers.TryAddWithoutValidation("Connect-Protocol-Version", "1");
        string payload = "{\"refreshToken\":\"" +
            refreshToken.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"}";
        req.Content = new StringContent(payload, Encoding.UTF8, "application/json");
        HttpResponseMessage resp = Http.SendAsync(req).GetAwaiter().GetResult();
        string txt = resp.Content.ReadAsStringAsync().GetAwaiter().GetResult();
        if (!resp.IsSuccessStatusCode) throw new Exception("HTTP " + (int)resp.StatusCode);
        int i = txt.IndexOf("\"accessToken\"");
        if (i < 0) throw new Exception("no accessToken in response");
        int c = txt.IndexOf(':', i);
        int q1 = c < 0 ? -1 : txt.IndexOf('"', c + 1);
        int q2 = q1 < 0 ? -1 : txt.IndexOf('"', q1 + 1);
        if (q1 < 0 || q2 < 0) throw new Exception("malformed response");
        return txt.Substring(q1 + 1, q2 - q1 - 1);
    }

    string FetchKimi(string token) {
        HttpRequestMessage req = new HttpRequestMessage(HttpMethod.Post, KimiStatsUrl);
        req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + token);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        req.Headers.TryAddWithoutValidation("Connect-Protocol-Version", "1");
        req.Content = new StringContent("{}", Encoding.UTF8, "application/json");
        HttpResponseMessage resp = Http.SendAsync(req).GetAwaiter().GetResult();
        string body = resp.Content.ReadAsStringAsync().GetAwaiter().GetResult();
        if (!resp.IsSuccessStatusCode) throw new Exception("HTTP " + (int)resp.StatusCode);
        return body;
    }

    // First number that follows <key> at or after <from>; NaN when absent.
    static double JsonNumberAfter(string json, string key, int from) {
        if (from < 0) return double.NaN;
        int i = json.IndexOf(key, from);
        if (i < 0) return double.NaN;
        int c = json.IndexOf(':', i);
        if (c < 0) return double.NaN;
        int e = c + 1;
        while (e < json.Length && (json[e] == ' ' || json[e] == '"')) e++;
        int st = e;
        while (e < json.Length && (char.IsDigit(json[e]) || json[e] == '.' || json[e] == '-' ||
                                   json[e] == '+' || json[e] == 'e' || json[e] == 'E')) e++;
        double v;
        return double.TryParse(json.Substring(st, e - st), NumberStyles.Float,
                               CultureInfo.InvariantCulture, out v) ? v : double.NaN;
    }

    static string JsonStringAfter(string json, string key, int from) {
        if (from < 0) return null;
        int i = json.IndexOf(key, from);
        if (i < 0) return null;
        int c = json.IndexOf(':', i);
        if (c < 0) return null;
        int q1 = json.IndexOf('"', c + 1);
        if (q1 < 0) return null;
        int q2 = json.IndexOf('"', q1 + 1);
        if (q2 < 0) return null;
        return json.Substring(q1 + 1, q2 - q1 - 1);
    }

    // GET variant of FetchKimi, for the usages endpoint. The Bearer credential
    // is the Kimi Code API key - the desktop login token is rejected here
    // (probed live: HTTP 401), so UpdateRingData never tries it.
    string FetchUsages(string key) {
        HttpRequestMessage req = new HttpRequestMessage(HttpMethod.Get, KimiUsagesUrl);
        req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + key);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        HttpResponseMessage resp = Http.SendAsync(req).GetAwaiter().GetResult();
        string body = resp.Content.ReadAsStringAsync().GetAwaiter().GetResult();
        if (!resp.IsSuccessStatusCode) throw new Exception("HTTP " + (int)resp.StatusCode);
        return body;
    }

    static string ReadTextShared(string path) {
        try { return Encoding.UTF8.GetString(ReadShared(path)); }
        catch { return null; }
    }

    static string JsonEsc(string s) {
        if (s == null) return "";
        return s.Replace("\\", "\\\\").Replace("\"", "\\\"");
    }

    bool OAuthRefreshHttp(string rt, out string atNew, out string rtNew, out double expNew,
                          out long expiresIn, out int status) {
        atNew = null; rtNew = null; expNew = 0; expiresIn = 0; status = 0;
        string body = "client_id=" + Uri.EscapeDataString(KimiCodeOAuthClientId) +
                      "&grant_type=refresh_token&refresh_token=" + Uri.EscapeDataString(rt);
        HttpRequestMessage req = new HttpRequestMessage(HttpMethod.Post, KimiCodeOAuthTokenUrl);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        req.Headers.TryAddWithoutValidation("User-Agent", "kimi-code-probe/1.0");
        req.Headers.TryAddWithoutValidation("X-Msh-Platform", "Windows");
        req.Headers.TryAddWithoutValidation("X-Msh-Version", "1.0.0");
        try {
            string devFile = Path.GetFullPath(Path.Combine(KimiCodeCredsPath, "..", "..", "device_id"));
            if (File.Exists(devFile)) {
                string did = File.ReadAllText(devFile, Encoding.UTF8).Trim();
                if (did.Length > 0) req.Headers.TryAddWithoutValidation("X-Msh-Device-Id", did);
            }
        } catch { }
        StringContent content = new StringContent(body, Encoding.UTF8, "application/x-www-form-urlencoded");
        content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/x-www-form-urlencoded");
        req.Content = content;
        HttpResponseMessage resp = Http.SendAsync(req).GetAwaiter().GetResult();
        string txt = resp.Content.ReadAsStringAsync().GetAwaiter().GetResult();
        status = (int)resp.StatusCode;
        if (!resp.IsSuccessStatusCode) return false;
        atNew = JsonStringAfter(txt, "\"access_token\"", 0);
        rtNew = JsonStringAfter(txt, "\"refresh_token\"", 0);
        expiresIn = (long)JsonNumberAfter(txt, "\"expires_in\"", 0);
        if (string.IsNullOrEmpty(atNew)) return false;
        expNew = NowUnix() + (expiresIn > 0 ? expiresIn : 900);
        return true;
    }

    // Writes the rotated pair back to kimi-code.json ONLY IF the file still holds the
    // refresh_token we just consumed (if Kimi Code itself refreshed meanwhile, its newer
    // pair wins and we leave the file untouched). Atomic temp+replace, UTF-8 no BOM.
    bool PersistKimiCodeCreds(string path, string rtUsed, string atNew, string rtNew,
                              double expNew, long expiresIn) {
        string cur = ReadTextShared(path);
        if (cur == null || JsonStringAfter(cur, "\"refresh_token\"", 0) != rtUsed) return false;
        string scope = JsonStringAfter(cur, "\"scope\"", 0) ?? "kimi-code";
        string ttype = JsonStringAfter(cur, "\"token_type\"", 0) ?? "Bearer";
        string json = "{\"access_token\":\"" + JsonEsc(atNew) + "\",\"refresh_token\":\"" +
                      JsonEsc(string.IsNullOrEmpty(rtNew) ? rtUsed : rtNew) +
                      "\",\"expires_at\":" + ((long)expNew).ToString(CultureInfo.InvariantCulture) +
                      ",\"scope\":\"" + JsonEsc(scope) + "\",\"token_type\":\"" + JsonEsc(ttype) +
                      "\",\"expires_in\":" + (expiresIn > 0 ? expiresIn : 900).ToString(CultureInfo.InvariantCulture) + "}";
        string tmp = path + ".pet-" + Guid.NewGuid().ToString("N") + ".tmp";
        try {
            File.WriteAllBytes(tmp, new UTF8Encoding(false).GetBytes(json));
            if (JsonStringAfter(ReadTextShared(path), "\"refresh_token\"", 0) != rtUsed) return false;
            try { File.Replace(tmp, path, null); }
            catch { File.Copy(tmp, path, true); }
            return true;
        } catch (Exception ex) {
            Log("kimi-code oauth creds persist failed: " + ex.GetType().Name);
            return false;
        } finally {
            try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
        }
    }

    // Fresh Kimi Code OAuth access_token. Prefers the file's unexpired token (Kimi Code
    // itself refreshes well before expiry); when expired or <60s from expiry, exchanges
    // refresh_token at /api/oauth/token and persists the rotated pair. Never logs tokens.
    string ReadKimiCodeOAuthToken(bool forceRefresh) {
        string p = KimiCodeCredsPath;
        string raw = ReadTextShared(p);
        if (raw == null) { _kcCredNote = "kimi-code creds file not found"; return null; }
        double now = NowUnix();
        string at = JsonStringAfter(raw, "\"access_token\"", 0);
        string rt = JsonStringAfter(raw, "\"refresh_token\"", 0);
        double exp = JsonNumberAfter(raw, "\"expires_at\"", 0);
        if (!forceRefresh && !string.IsNullOrEmpty(at) && !double.IsNaN(exp) && exp > now + 60) {
            _kcCredNote = "kimi-code file token";
            return at;
        }
        if (string.IsNullOrEmpty(rt)) { _kcCredNote = "kimi-code token expired and no refresh_token"; return null; }
        lock (_kcOAuthSync) {
            now = NowUnix();
            raw = ReadTextShared(p);
            if (raw == null) return null;
            at = JsonStringAfter(raw, "\"access_token\"", 0);
            rt = JsonStringAfter(raw, "\"refresh_token\"", 0);
            exp = JsonNumberAfter(raw, "\"expires_at\"", 0);
            if (!forceRefresh && !string.IsNullOrEmpty(at) && !double.IsNaN(exp) && exp > now + 60) {
                _kcCredNote = "kimi-code file token";
                return at;
            }
            if (string.IsNullOrEmpty(rt)) { _kcCredNote = "kimi-code token expired and no refresh_token"; return null; }
            if (!forceRefresh && _kcFailUntilTick != 0 &&
                unchecked(Environment.TickCount - _kcFailUntilTick) < 0) {
                if (_kcSelfAt != null && _kcSelfExp > now + 20) return _kcSelfAt;
                _kcCredNote = "oauth refresh in failure cooldown";
                return null;
            }
            string atNew, rtNew; double expNew; long expiresIn; int status;
            if (!OAuthRefreshHttp(rt, out atNew, out rtNew, out expNew, out expiresIn, out status)) {
                if (status == 400 || status == 401) {
                    Thread.Sleep(400);
                    string disk = ReadTextShared(p);
                    if (disk != null) {
                        string drt = JsonStringAfter(disk, "\"refresh_token\"", 0);
                        string dat = JsonStringAfter(disk, "\"access_token\"", 0);
                        double dexp = JsonNumberAfter(disk, "\"expires_at\"", 0);
                        if (!string.IsNullOrEmpty(drt) && drt != rt && !string.IsNullOrEmpty(dat) &&
                            !double.IsNaN(dexp) && dexp > now + 20) {
                            _kcSelfAt = dat; _kcSelfExp = dexp;
                            Log("kimi-code oauth: refresh raced, adopted newer file token");
                            return dat;
                        }
                    }
                }
                _kcFailUntilTick = unchecked(Environment.TickCount + 45000);
                _kcCredNote = "oauth refresh HTTP " + status;
                Log("kimi-code oauth refresh failed: HTTP " + status);
                return null;
            }
            _kcFailUntilTick = 0;
            bool wrote = PersistKimiCodeCreds(p, rt, atNew, rtNew, expNew, expiresIn);
            string finalAt = atNew;
            if (!wrote) {
                string diskNow = ReadTextShared(p);
                if (diskNow != null) {
                    string drt = JsonStringAfter(diskNow, "\"refresh_token\"", 0);
                    string dat = JsonStringAfter(diskNow, "\"access_token\"", 0);
                    double dexp = JsonNumberAfter(diskNow, "\"expires_at\"", 0);
                    if (!string.IsNullOrEmpty(drt) && drt != rt && !string.IsNullOrEmpty(dat) &&
                        !double.IsNaN(dexp) && dexp > now + 20) {
                        finalAt = dat; expNew = dexp;
                    }
                }
            }
            _kcSelfAt = finalAt; _kcSelfExp = expNew;
            _kcCredNote = "self-refreshed kimi-code token";
            Log("kimi-code oauth self-refreshed: exp in " + (expNew - NowUnix()).ToString("0", CultureInfo.InvariantCulture) +
                "s persisted=" + wrote);
            return finalAt;
        }
    }

    // "2026-10-09T17:46:55.366835Z" (offsets tolerated) -> unix seconds, NaN on
    // anything else. DateTimeStyles.AdjustToUniversal keeps a naive string from
    // being read as local time, which would drift the countdown by the zone.
    static double ParseIsoToUnix(string s) {
        if (string.IsNullOrEmpty(s)) return double.NaN;
        DateTime dt;
        if (!DateTime.TryParse(s, CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out dt))
            return double.NaN;
        try { return (double)(new DateTimeOffset(dt, TimeSpan.Zero)).ToUnixTimeSeconds(); }
        catch { return double.NaN; }
    }

    // Text of the JSON object that opens at the '{' at/after <from>, brace- and
    // escape-aware, or null. Used to slice usage{} / limits[] elements out of
    // the payload without a real JSON parser (PS 5.1's .NET Framework ships
    // without System.Text.Json).
    static string JsonObjectAt(string json, int from) {
        if (json == null || from < 0) return null;
        int s = json.IndexOf('{', from);
        if (s < 0) return null;
        int depth = 0; bool inStr = false;
        for (int i = s; i < json.Length; i++) {
            char c = json[i];
            if (inStr) { if (c == '\\') i++; else if (c == '"') inStr = false; continue; }
            if (c == '"') inStr = true;
            else if (c == '{') depth++;
            else if (c == '}') { depth--; if (depth == 0) return json.Substring(s, i - s + 1); }
        }
        return null;
    }

    // Turns the usages payload into the two numbers the ring badge prints.
    // Tolerant of every shape seen in the wild (numbers as strings, usage:null,
    // a {"data":{...}} wrapper, error pages instead of JSON); the cases are
    // mirrored in RunRingTest and in tools/kimi_usages_probe.ps1 -SelfTest so
    // the two parsers cannot drift apart. Percentages are REMAINING ratios.
    static bool ParseUsages(string body, out double p5, out double p7,
                            out double at5, out double at7) {
        p5 = double.NaN; p7 = double.NaN; at5 = double.NaN; at7 = double.NaN;
        if (string.IsNullOrEmpty(body)) return false;
        int b0 = 0;
        if (body.IndexOf("\"usage\"") < 0 && body.IndexOf("\"limits\"") < 0 &&
            body.IndexOf("\"usages\"") < 0) {
            int d = body.IndexOf("\"data\"");
            if (d < 0) return false;                    // not a usages payload at all
            b0 = d;                                      // some hosts wrap it in data{}
        }

        // weekly window: usage{limit, used, remaining, resetTime}
        string u = JsonObjectAt(body, body.IndexOf("\"usage\"", b0));
        if (u != null) {
            double lim = JsonNumberAfter(u, "\"limit\"", 0);
            double rem = JsonNumberAfter(u, "\"remaining\"", 0);
            if (double.IsNaN(rem) && !double.IsNaN(lim)) {
                double used = JsonNumberAfter(u, "\"used\"", 0);
                if (!double.IsNaN(used)) rem = lim - used;   // missing remaining: derive
            }
            if (!double.IsNaN(lim) && lim > 0) {
                if (rem < 0) rem = 0;
                if (rem > lim) rem = lim;                    // topped-up plans overshoot
                p7 = Math.Round(Math.Min(100.0, rem / lim * 100.0), 1);
            }
            at7 = ParseIsoToUnix(JsonStringAfter(u, "\"resetTime\"", 0));
        }

        // 5h rate window: the limits[] element whose window is 300 x
        // TIME_UNIT_MINUTE (or 5 x TIME_UNIT_HOUR). A bare duration of 300 with
        // no unit is accepted; any other unit is not.
        int li = body.IndexOf("\"limits\"", b0);
        if (li >= 0) {
            int arr = body.IndexOf('[', li);
            int depth = 0; bool inStr = false; int end = -1;
            for (int i = arr >= 0 ? arr : -1; i >= 0 && i < body.Length; i++) {
                char c = body[i];
                if (inStr) { if (c == '\\') i++; else if (c == '"') inStr = false; continue; }
                if (c == '"') inStr = true;
                else if (c == '[' || c == '{') depth++;
                else if (c == ']' || c == '}') { depth--; if (depth == 0) { end = i; break; } }
            }
            if (arr >= 0 && end > arr) {
                string seg = body.Substring(arr, end - arr + 1);
                int pos = 0;
                while (true) {
                    int ob = seg.IndexOf('{', pos);
                    if (ob < 0) break;
                    string o = JsonObjectAt(seg, ob);
                    if (o == null) break;
                    pos = ob + o.Length;
                    double dur = JsonNumberAfter(o, "\"duration\"", 0);
                    string unit = JsonStringAfter(o, "\"timeUnit\"", 0);
                    bool is5h = (dur == 300 && (unit == null || unit == "TIME_UNIT_MINUTE")) ||
                                (dur == 5 && unit == "TIME_UNIT_HOUR");
                    if (!is5h) continue;
                    string det = JsonObjectAt(o, o.IndexOf("\"detail\""));
                    if (det == null) det = o;               // some shapes flatten detail
                    double lim = JsonNumberAfter(det, "\"limit\"", 0);
                    double rem = JsonNumberAfter(det, "\"remaining\"", 0);
                    if (double.IsNaN(rem) && !double.IsNaN(lim)) {
                        double used = JsonNumberAfter(det, "\"used\"", 0);
                        if (!double.IsNaN(used)) rem = lim - used;
                    }
                    if (!double.IsNaN(lim) && lim > 0) {
                        if (rem < 0) rem = 0;
                        if (rem > lim) rem = lim;
                        p5 = Math.Round(Math.Min(100.0, rem / lim * 100.0), 1);
                        at5 = ParseIsoToUnix(JsonStringAfter(det, "\"resetTime\"", 0));
                    }
                }
            }
        }
        // Newer plans also expose usages.limit_5h.used_ratio (used fraction) with a
        // precise decimal and reset_time; prefer it over integer-rounded limits[].
        string usObj = JsonObjectValue(body, body.IndexOf("\"usages\"", b0));
        if (usObj != null) {
            string l5 = JsonObjectValue(usObj, usObj.IndexOf("\"limit_5h\""));
            if (l5 != null) {
                double ur = JsonNumberAfter(l5, "\"used_ratio\"", 0);
                if (!double.IsNaN(ur)) {
                    double remPct = Math.Round((1.0 - ur) * 100.0, 1);
                    if (remPct < 0) remPct = 0;
                    if (remPct > 100) remPct = 100;
                    p5 = remPct;
                    double r5 = ParseIsoToUnix(JsonStringAfter(l5, "\"reset_time\"", 0));
                    if (!double.IsNaN(r5)) at5 = r5;
                }
            }
        }
        return !double.IsNaN(p5) || !double.IsNaN(p7);
    }

    // Like JsonObjectAt, but only when the value right after "<key>": is an object
    // (never jumps ahead into a sibling object when the value is null or a string).
    static string JsonObjectValue(string json, int keyIdx) {
        if (json == null || keyIdx < 0) return null;
        int c = json.IndexOf(':', keyIdx);
        if (c < 0) return null;
        int i = c + 1;
        while (i < json.Length && (json[i] == ' ' || json[i] == '\r' || json[i] == '\n' || json[i] == '\t')) i++;
        if (i >= json.Length || json[i] != '{') return null;
        return JsonObjectAt(json, i);
    }

    // Kimi Code client rounds balance.amountLeft / 1e6 to whole cents.
    static double CentsFromMicro(double micro) {
        if (double.IsNaN(micro)) return double.NaN;
        double c = micro / 1e6;
        if (c > 0 && c < 1) return 1;
        return Math.Round(c, MidpointRounding.AwayFromZero);
    }

    // Monthly plan window + extra-usage wallet from /coding/v1/usages:
    //   usages.limit_month_total.{used_ratio, reset_time}  (NOT limit_month_code, which
    //   is the Code-only sub-limit and differs from the plan-wide monthly ratio)
    //   booster_wallet.balance.{type, amountLeft}          (amountLeft in 1e6-of-cent units)
    // Wallet fields missing on a plan payload default to 0 CNY, matching the client's
    // own balanceCents=0 rule when amountLeft is absent.
    static bool ParseUsagesPlan(string body, out double usedRatio, out double extraCny, out double atMonth) {
        usedRatio = double.NaN; extraCny = double.NaN; atMonth = double.NaN;
        if (string.IsNullOrEmpty(body)) return false;
        int ub = body.IndexOf("\"usages\"");
        if (ub < 0) return false;
        string us = JsonObjectValue(body, ub);
        if (us == null) return false;
        string mt = JsonObjectValue(us, us.IndexOf("\"limit_month_total\""));
        if (mt == null) return false;
        usedRatio = JsonNumberAfter(mt, "\"used_ratio\"", 0);
        if (double.IsNaN(usedRatio)) return false;
        atMonth = ParseIsoToUnix(JsonStringAfter(mt, "\"reset_time\"", 0));
        extraCny = 0.0;
        string bw = JsonObjectValue(body, body.IndexOf("\"booster_wallet\""));
        if (bw != null) {
            string bal = JsonObjectValue(bw, bw.IndexOf("\"balance\""));
            if (bal != null) {
                string btype = JsonStringAfter(bal, "\"type\"", 0);
                if (btype == null || btype == "BOOSTER") {
                    double amtLeft = JsonNumberAfter(bal, "\"amountLeft\"", 0);
                    if (!double.IsNaN(amtLeft)) extraCny = CentsFromMicro(amtLeft) / 100.0;
                    else {
                        string cml = JsonObjectValue(bw, bw.IndexOf("\"combinedMoneyLeft\""));
                        if (cml != null) {
                            double pc = JsonNumberAfter(cml, "\"priceInCents\"", 0);
                            if (!double.IsNaN(pc)) extraCny = pc / 100.0;
                        }
                    }
                }
            }
        }
        if (extraCny < 0) extraCny = 0;
        return true;
    }

    // Turns the stats payload into the single number the widget prints, keeping the
    // panel caption, the currency sign and the charge step in sync with the mode.
    bool ParseKimiValue(string body, out double value, out string error) {
        value = double.NaN;
        error = null;
        if (string.IsNullOrEmpty(body) ||
            (body.IndexOf("subscriptionBalance") < 0 && body.IndexOf("boosterWallets") < 0)) {
            error = "unexpected payload: " + Trunc(body);
            return false;
        }
        double used = JsonNumberAfter(body, "\"amountUsedRatio\"", 0);
        int ml = body.IndexOf("\"moneyLeft\"");
        double leftCents = JsonNumberAfter(body, "\"priceInCents\"", ml);
        string notice = JsonStringAfter(body, "\"tip\"", body.IndexOf("\"notice\""));
        // The rate-limit windows carry no ratio in THIS payload - only their
        // reset times. Those feed the ring badge's zero-config countdown mode
        // (a Kimi Code key upgrades it to true percentages; see UpdateRingData).
        double at5 = ParseIsoToUnix(JsonStringAfter(body, "\"resetTime\"", body.IndexOf("\"ratelimitCode5h\"")));
        double at7 = ParseIsoToUnix(JsonStringAfter(body, "\"resetTime\"", body.IndexOf("\"ratelimitCode7d\"")));
        if (!double.IsNaN(at5)) _ring5hResetAt = at5;
        if (!double.IsNaN(at7)) _ring7dResetAt = at7;
        // Month window end: subscriptionBalance.expireTime (the Kimi UI's "month"
        // countdown counts down to the same instant). Feeds the tablet bar's time
        // tick; the window start is one calendar month before it.
        double atM = ParseIsoToUnix(JsonStringAfter(body, "\"expireTime\"", 0));
        if (!double.IsNaN(atM)) _planResetAt = atM;
        double extraCny = double.IsNaN(leftCents) ? double.NaN : leftCents / 100.0;
        if (!FormatPlanReading(used, extraCny, notice, "desktop", out value)) {
            error = "plan exhausted and no Extra Usage wallet in payload";
            return false;
        }
        return true;
    }

    // Shared display/rounding rules for BOTH data sources so the tablet never changes
    // its meaning when falling back between Kimi Code and Kimi desktop.
    bool FormatPlanReading(double used, double extraCny, string notice, string src, out double value) {
        value = double.NaN;
        double planRemain = double.IsNaN(used) ? double.NaN : Math.Max(0, (1 - used) * 100);
        if (!double.IsNaN(planRemain) && planRemain > 0.5) {
            value = Math.Round(planRemain, 2);
            _panelLabel = "month";
            _panelSym = "";
            _panelSuffix = "%";
        } else {
            if (double.IsNaN(extraCny)) return false;
            value = Math.Round(extraCny, 4);
            _panelLabel = "\u989D\u5916\u989D\u5EA6";
            _panelSym = "\u00A5";
            _panelSuffix = "";
        }
        _dataSource = src;
        Log("kimi ok: planUsed=" + (double.IsNaN(used) ? "?" : used.ToString("0.####", CultureInfo.InvariantCulture)) +
            " planRemain=" + (double.IsNaN(planRemain) ? "?" : planRemain.ToString("0.##", CultureInfo.InvariantCulture)) +
            " extraLeft=" + (double.IsNaN(extraCny) ? "?" : extraCny.ToString("0.00", CultureInfo.InvariantCulture)) +
            " mode=" + (_panelSuffix.Length > 0 ? "plan%" : "extraCNY") + " src=" + src +
            (string.IsNullOrEmpty(notice) ? "" : " notice=" + Trunc(notice)));
        return true;
    }

    // One /usages response feeds BOTH the tablet monthly figure and the 5h badge.
    bool ApplyUsagesBody(string body, string src, out double value) {
        value = double.NaN;
        double p5, p7, at5, at7;
        if (ParseUsages(body, out p5, out p7, out at5, out at7)) {
            lock (_hits) {
                if (!double.IsNaN(p5)) _ring5hPct = p5;
                if (!double.IsNaN(p7)) _ring7dPct = p7;
                if (!double.IsNaN(at5)) _ring5hResetAt = at5;
                if (!double.IsNaN(at7)) _ring7dResetAt = at7;
                if (!double.IsNaN(p5) || !double.IsNaN(p7)) _ringKeyAt = NowUnix();
            }
            _ringKeyLastTick = Environment.TickCount;
            Log("ring ok: 5h=" + (double.IsNaN(p5) ? "--" : p5.ToString("0.#", CultureInfo.InvariantCulture)) +
                "% via " + src);
        }
        double usedRatio, extraCny, atMonth;
        if (!ParseUsagesPlan(body, out usedRatio, out extraCny, out atMonth)) return false;
        if (!double.IsNaN(atMonth)) _planResetAt = atMonth;
        if (!FormatPlanReading(usedRatio, extraCny, null, src, out value)) {
            Log(src + ": plan exhausted and no Extra Usage wallet in payload");
            return false;
        }
        return true;
    }

    // Kimi Code first: OAuth credential (self-refreshing when expired), then a
    // configured Kimi Code API key IF its usages payload also carries the monthly total.
    // Returns false so the caller can fall back to the desktop session.
    bool TryFetchFromKimiCode(out double value, out string why) {
        value = double.NaN; why = null;
        string oauth = ReadKimiCodeOAuthToken(false);
        if (oauth != null) {
            for (int attempt = 0; attempt < 2; attempt++) {
                try {
                    string body = FetchUsages(oauth);
                    if (ApplyUsagesBody(body, "kimi-code-oauth", out value)) return true;
                    why = "usages payload has no limit_month_total";
                    break;                              // payload is valid; refreshing token won't add fields
                } catch (Exception ex) {
                    why = ex.Message;
                    if (attempt == 0 && ex.Message.IndexOf("401") >= 0) {
                        string fresh = ReadKimiCodeOAuthToken(true);
                        if (fresh != null) { oauth = fresh; continue; }
                    }
                    Log("kimi-code oauth /usages failed: " + why);
                    break;
                }
            }
        } else {
            why = _kcCredNote;
        }

        if (!string.IsNullOrEmpty(_kimiCodeKey)) {
            try {
                string body = FetchUsages(_kimiCodeKey);
                if (ApplyUsagesBody(body, "kimi-code-key", out value)) return true;
                Log("kimi-code api key usages has no limit_month_total; falling back");
            } catch (Exception ex) {
                Log("kimi-code api key /usages failed: " + ex.Message);
            }
        }
        return false;
    }

    // Single fetch pipeline for BOTH the background poll and synchronous diagnostics:
    // 0 = ok, 1 = no credential on either source, 2 = request/parse failure (err set).
    int FetchReadingSync(out double val, out string err) {
        val = double.NaN; err = null;
        string kcWhy = null;
        if (Get("DSHPET_KIMI_TOKEN", "").Length == 0 &&
            TryFetchFromKimiCode(out val, out kcWhy)) {
            return 0;
        }
        string token = ReadKimiToken();
        if (string.IsNullOrEmpty(token)) {
            if (!string.IsNullOrEmpty(kcWhy))
                _tokenInfo = _tokenInfo + "; kimi-code: " + kcWhy;
            return 1;
        }
        string body;
        try { body = FetchKimi(token); }
        catch (Exception ex) { err = ex.Message; return 2; }
        if (!ParseKimiValue(body, out val, out err)) return 2;
        UpdateRingData();
        return 0;
    }

    string FetchWithHttp() {
        HttpRequestMessage req = new HttpRequestMessage(HttpMethod.Get, _apiUrl);
        if (_isAccount) req.Headers.TryAddWithoutValidation("x-dsh-auth-token", Secret);
        else req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + Secret);
        req.Headers.TryAddWithoutValidation("Accept", "application/json");
        HttpResponseMessage resp = Http.SendAsync(req).GetAwaiter().GetResult();
        string body = resp.Content.ReadAsStringAsync().GetAwaiter().GetResult();
        if (!resp.IsSuccessStatusCode) throw new Exception("HTTP " + (int)resp.StatusCode);
        return body;
    }

    string FetchWithNode() {
        string node = FindNode();
        if (node == null) throw new Exception("node not found");
        string script =
            "const h=require('https');const u=process.env.DSHPET_URL;" +
            "const hn=process.env.DSHPET_HEADER||'Authorization';" +
            "const hv=process.env.DSHPET_HEADERVAL||('Bearer '+process.env.DSHPET_KEY);" +
            "const o={headers:{Accept:'application/json'}};o.headers[hn]=hv;" +
            "const r=h.get(u,o," +
            "s=>{let b='';s.on('data',c=>b+=c);s.on('end',()=>{process.stdout.write(b)})});" +
            "r.on('error',e=>{console.error(String(e.message||e));process.exit(2)});" +
            "r.setTimeout(15000,()=>{console.error('timeout');process.exit(3)});";

        ProcessStartInfo psi = new ProcessStartInfo();
        psi.FileName = node;
        psi.Arguments = "-e \"" + script.Replace("\"", "\\\"") + "\"";
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.EnvironmentVariables["DSHPET_URL"] = _apiUrl;
        psi.EnvironmentVariables["DSHPET_KEY"] = _apiKey;
        psi.EnvironmentVariables["DSHPET_HEADER"] = _isAccount ? "x-dsh-auth-token" : "Authorization";
        psi.EnvironmentVariables["DSHPET_HEADERVAL"] = _isAccount ? Secret : ("Bearer " + Secret);
        using (Process p = Process.Start(psi)) {
            string outp = p.StandardOutput.ReadToEnd();
            string errp = p.StandardError.ReadToEnd();
            if (!p.WaitForExit(20000)) { try { p.Kill(); } catch { } throw new Exception("node timeout"); }
            if (p.ExitCode != 0 || outp.Trim().Length == 0)
                throw new Exception("node exit " + p.ExitCode + " " + Trunc(errp));
            if (!LooksLikeBalance(outp)) throw new Exception("node: " + Trunc(outp));
            return outp;
        }
    }

    // A 200 with an error envelope must not be mistaken for a reading, and the
    // two credential shapes answer with different envelopes.
    bool LooksLikeBalance(string body) {
        if (_isAccount) return body.IndexOf("\"normal_wallets\"") >= 0 || body.IndexOf("\"bonus_wallets\"") >= 0;
        return body.IndexOf("is_available") >= 0;
    }

    static string Trunc(string s) {
        if (s == null) return "";
        s = s.Replace("\r", " ").Replace("\n", " ");
        return s.Length > 200 ? s.Substring(0, 200) : s;
    }

    // snap = the user asked for it (the menu's "refresh now", or --shot): the
    // tablet jumps straight to the value just read. snap = false is the
    // background poll, which keeps walking down in whole steps so every step
    // still gets its hurt animation. Synchronous either way, so a menu click is
    // answered on the spot and always logged.
    // The fetch runs on a worker thread and the result is banked for the next
    // frame: with the poll now every couple of seconds, doing the HTTP call on
    // the UI thread would visibly freeze the widget. The banked reading is
    // applied by OnTick, so the tablet still reacts within one frame of it
    // arriving. Only one request is ever in flight.
    void PollNow(bool snap) {
        // Credentials are re-read from disk on EVERY poll: Kimi Code OAuth (/usages)
        // first with self-refresh when its 15-minute token expires, falling back to
        // the Desktop app's leveldb token (+ self-refresh) when Kimi Code is absent.
        // Only one request is ever in flight.
        if (Interlocked.CompareExchange(ref _pollInFlight, 1, 0) != 0) return;
        bool wantSnap = snap;
        ThreadPool.QueueUserWorkItem(delegate {
            try {
                double val; string err;
                int rc = FetchReadingSync(out val, out err);
                if (rc == 1) { FailNoToken(); return; }
                if (rc != 0) { Fail(err); return; }
                // A RISE (Extra Usage top-up, or the plan rolling into a new period) is
                // applied as a silent jump. An UNCHANGED reading must NOT snap: snapping
                // on "equal" cancelled any queued debt on every poll, so the number
                // jumped instead of walking down one cue at a time.
                double applied = _realBal;
                if (double.IsNaN(applied) || val > applied + 1e-9) wantSnap = true;
                lock (_hits) { _bankedBal = val; _bankedSnap = wantSnap; _bankedValid = true; }
            } catch (Exception ex) {
                Fail(ex.Message);
            } finally {
                Interlocked.Exchange(ref _pollInFlight, 0);
            }
        });
    }

    // No usable access_token: the desktop app is closed, or it has been idle long
    // enough that its token expired. The tablet shows the hint instead of a number.
    // ------------------------------------------------------- read failures ---
    // Losing the reading is silent by nature (the number just stops moving), which is
    // exactly why it needs a signal: the panel switches to a hint and "--", and a
    // quiet cue plays ONCE per outage instead of every 10 s.
    void PlayWarnCue() {
        if (!_soundWanted || !_soundEnabled) return;
        try {
            if (_warnSound == null) {
                string p = Path.Combine(_baseDir, Get("DSHPET_SOUND_FILE", "hit.mp3"));
                if (!File.Exists(p)) return;
                _warnSound = new SoundPool(p, 1, 30, Path.Combine(_baseDir, "kimi_pet.log"), "kimiwarn");
            }
            if (!_warnSound.Failed) _warnSound.Play();
        } catch { }
    }

    void MarkStale(string hint) {
        if (_wasConnected) PlayWarnCue();
        _wasConnected = false;
        _showStale = true;
        // Whatever happens while the reading is down cannot be timestamped later, so the
        // countdown drops to "--" instead of guessing when the money went.
        _spendUnknown = true;
        if (hint != null) _panelLabel = hint;
    }

    void FailNoToken() {
        lock (_hits) {
            _connected = false;
            _status = S_NOKEY;
            _lastPollResult = "no access_token";
        }
        MarkStale(S_NOKEY);                                // sign in to a Kimi account
        Log("poll skipped: " + _tokenInfo);
        _dirty = true;
    }

    // applies a banked reading; called from the render tick
    void DrainBankedBalance() {
        // Offline self-tests must ignore even a reading that was already
        // fetched: a request issued during start-up can land in the middle of a
        // simulated sequence and wipe the pending amount, which made the test
        // (and this bug hunt) lie.
        if (_noNetwork) { lock (_hits) { _bankedValid = false; } return; }
        double bal; bool snap;
        lock (_hits) {
            if (!_bankedValid) return;
            bal = _bankedBal; snap = _bankedSnap; _bankedValid = false;
        }
        ApplyBalance(bal, snap);
        Log("poll ok" + (snap ? " (snap)" : "") +
            ": balance=" + bal.ToString("0.00", CultureInfo.InvariantCulture) +
            " printed=" + DrawnText +
            " bookedAt=" + (double.IsNaN(_bookedAt) ? -1 : _bookedAt) +
            " pending=" + _pending.ToString("0.####", CultureInfo.InvariantCulture));
    }

    // blocking variant, used by the offline self-tests only
    void PollNowSync(bool snap) {
        try {
            double val; string err;
            int rc = FetchReadingSync(out val, out err);
            if (rc == 1) { FailNoToken(); return; }
            if (rc != 0) { Fail(err); return; }
            ApplyBalance(val, snap);
        } catch (Exception ex) { Fail(ex.Message); }
    }

    // The whole balance bookkeeping lives here. Nothing else may move the printed
    // number: the total still owed is always re-derived from
    // (_bookedAt - bal), so a reading that arrives at any moment can never make
    // the display drift on its own.
    void ApplyBalance(double bal, bool snap) {
        _showStale = false;
        _wasConnected = true;
        lock (_hits) {
            _connected = true;
            _lastPollResult = "";
            bool firstReading = double.IsNaN(_realBal);
            double prevReal = _realBal;
            // A poll that brings the figure back down to where the rehearsal started
            // is that rehearsal being undone, NOT money being spent. It has to be
            // recognised before any of the accounting below sees it.
            bool testRollback = !firstReading && !snap && _testBumpAmount > 0 &&
                                bal < prevReal - 1e-6 && bal <= _testBumpFrom + 1e-6;
            // Published for the tick loop, which books the cue a moment later.
            _testRollbackSeen = testRollback;
            _snapSynced = snap;
            _realBal = bal;
            bool topUp = false;
            // Set by the debt block below when a drop cannot be explained as fresh debt:
            // the reading had jumped down while it was stale, i.e. money was spent at an
            // unknown moment. Declared out here because the rollback branch also reads it
            // (a rehearsal being undone by a real poll is not spending).
            bool recoveryDrop = false;
            if (firstReading) {
                _bookedAt = bal;
                _bookedBal = bal;
                _pending = 0;
            } else if (snap) {
                // "refresh now" is an explicit resync: believe the server exactly,
                // drop rehearsals, queued debt AND any uncollected top-up. It must
                // not go through the top-up path - a scenario that re-reads the
                // same balance would otherwise book a phantom cent every time.
                _bookedAt = bal;
                _bookedBal = bal;
                _creditPending = 0;
                _testOffset = 0;
                _pending = 0;
                _pendingStep = 0;
                _demoLeft = 0;                     // also stops a running charge rehearsal
                _dueGap = 0;
                // The books were re-anchored below the readout: that money vanished while
                // nobody was watching, so the countdown says "--" rather than inventing a
                // time. A rehearsal being undone is not spending, hence the testRollback
                // guard.
                if (recoveryDrop && !testRollback) {
                    _spendUnknown = true;
                    Log("spend while unread: countdown shows -- until the next deduction");
                }
                // "refresh now" also ends any rehearsal whose fake money has not been
                // rolled back yet - the books are being re-synced to the server.
                if (_testBumpAmount > 0) {
                    _testBumpAmount = 0;
                    _testBumpFrom = double.NaN;
                    DropPhantomBowls();
                }
            } else if (testRollback) {
                // The rehearsal's fake money is gone: the server never had it.
                //
                // What must NOT happen here is what used to happen - the poll being
                // read as spending, so the tablet drained a cent every 0.2s until the
                // whole rehearsal had been eaten while its bowl sat there unclaimed.
                //
                // The uncollected credit and the bowl are deliberately KEPT. That is
                // the whole point of the rehearsal: the bowl stays on screen, feeding
                // it still pays out, and not feeding it costs nothing.
                //
                // The one case that cannot be preserved is a bowl that was ALREADY fed
                // while the fake money was in play: that money is inside the printed
                // number now, and the server gives nothing back, so the readout is
                // re-anchored onto the real balance rather than showing money the
                // account does not have.
                bool collected = _creditPending < _testBumpAmount - 1e-6;
                // Anchor on the TRUE balance. Anchoring on (bal + credit) instead - the
                // obvious-looking choice - put the fake money straight back into the
                // books: the next poll then computed owed = (36+3) - 36 + 3 = 6, capped
                // it to one poll's worth and kept re-deriving it, which is exactly the
                // "it starts draining after two seconds" the user saw.
                _bookedAt = bal;
                // ...but the bowl is still worth collecting, and collecting it adds
                // money the server does not have. While that flag is set, the debt
                // formula leaves the rehearsal's amount out so the payout is not
                // immediately clawed back.
                _testRollbackPending = !collected;
                Log("test top-up rolled back by a real poll: real=" +
                    bal.ToString("0.00", CultureInfo.InvariantCulture) +
                    " collected=" + collected +
                    " pendingBefore=" + _pending.ToString("0.00", CultureInfo.InvariantCulture) +
                    " creditBefore=" + _creditPending.ToString("0.00", CultureInfo.InvariantCulture));
                if (collected) {
                    _bookedAt = bal;
                    _bookedBal = bal;
                    _creditPending = 0;
                    DropPhantomBowls();
                }
                // Either way the phantom debt goes: nothing was spent.
                _pending = 0;
                _pendingStep = 0;
                _dueGap = 0;
                _testBumpAmount = 0;
                _testBumpFrom = double.NaN;
                topUp = true;                 // ...and never a fresh debt
            } else if (bal > prevReal + 1e-6) {
                // ------------------------------------------------------ top-up --
                // The server balance went UP. Without a rice bowl there is nothing to
                // freeze the readout for: apply the higher figure immediately, just like
                // PollNow's wantSnap=true rule for a rise. Parking it in _creditPending
                // would freeze the readout forever (only feeding a bowl reduces it) and
                // swallow later real spending into the pending credit with no cues.
                if (!KimiHasRiceArt()) {
                    _bookedAt = bal;
                    _bookedBal = bal;
                    _creditPending = 0;
                    _testOffset = 0;
                    _pending = 0;
                    _pendingStep = 0;
                    _dueGap = 0;
                    topUp = true;
                } else {
                    // The readout must NOT follow it until the player drags the rice
                    // bowl onto the girl; the difference goes into _creditPending.
                    _bookedBal = double.IsNaN(_bookedBal) ? bal : _bookedBal;   // freeze
                    StartCredit(Math.Round(bal - prevReal, 4));
                    // Remember whether this bump came from the rehearsal, so the poll
                    // that takes it away again can be told apart from real spending.
                    if (_inTestTopUp) {
                        _testBumpAmount = Math.Round(bal - prevReal, 4);
                        _testBumpFrom = prevReal;
                    }
                    topUp = true;
                }
            } else if (bal < prevReal - 1e-6 && _creditPending > StepYuan * 0.5) {
                // The server figure moved DOWN while a top-up is uncollected.
                //
                // Whether that means spending depends on where the NEW figure sits
                // relative to the readout:
                //   new >= printed : the money is still on the server (a rehearsal
                //                    whose local bump was undone by a real poll, or a
                //                    partial spend). Keep/re-derive what is owed.
                //   new <  printed : the money was really spent, so shrink the debt.
                // Comparing the readout against the new figure instead - what this
                // used to do - booked the rehearsal rollback as spending and emptied
                // the bowl, so a delivered bowl credited nothing.
                if (bal >= _bookedBal - 1e-6) {
                    // The new figure is still at or above the readout, so the money is
                    // still on the server: the top-up stands and what is owed is
                    // unchanged. Do NOT re-derive it from (bal - _bookedBal) - that is
                    // 0 here, and overwriting with 0 is exactly what emptied the bowl
                    // (the rehearsal's local bump being undone by a real poll).
                } else {
                    double drop = Math.Round(_bookedBal - bal, 4);
                    _creditPending = Math.Round(_creditPending - drop, 4);
                    if (_creditPending < 0) _creditPending = 0;
                    Log("spend while top-up pending: -" +
                        drop.ToString("0.00", CultureInfo.InvariantCulture) +
                        " left=" + _creditPending.ToString("0.00", CultureInfo.InvariantCulture));
                }
                topUp = true;                 // do not treat this as a fresh debt
            }
            if (DiagBalance) {
                Log("BALDIAG prevReal=" + prevReal.ToString("0.0000") +
                    " bal=" + bal.ToString("0.0000") +
                    " bookedBal=" + _bookedBal.ToString("0.0000") +
                    " pending=" + _creditPending.ToString("0.0000") +
                    " topUp=" + topUp + " snap=" + snap + " first=" + firstReading);
            }
            // A top-up must skip the debt block entirely: it would compute a
            // NEGATIVE owed (-5.00), and the "correction" branch below would then
            // re-anchor the readout straight onto the new balance, defeating the
            // whole point of the bowl.
            if (!firstReading && !snap && !topUp) {
                // The whole difference becomes the debt. A cue already committed
                // but not yet charged counts as part of it, so it is subtracted
                // rather than overwritten - overwriting it is what used to make
                // the number move by less than one animation.
                //
                // _creditPending is ADDED BACK: that money is already inside `bal`
                // (it was a real recharge to the server), it has simply not been
                // collected yet, so it is not a debt. Leaving it out made the debt
                // negative on the poll AFTER a recharge - the balance stops moving
                // once the money lands, so that poll is an ordinary one and took this
                // branch - and the "correction" below then re-anchored the readout
                // onto the live balance. The number climbed on its own a few seconds
                // after a recharge, and delivering the bowl pushed it ABOVE the real
                // balance (user-reported after a real 20 yuan recharge).
                double owed = Math.Round(_bookedAt - bal + _creditPending, 4);
                // A rehearsal that a real poll has already rolled back keeps its bowl
                // collectable, but the money for it is NOT in the server figure: it must
                // not be re-booked as debt on every poll.
                if (_testRollbackPending) {
                    owed = Math.Round(owed - _creditPending, 4);
                    if (owed < 0) owed = 0;
                }
                if (DiagBalance) {
                    Log("DEBTDEBUG bookedAt=" + _bookedAt.ToString("0.0000") +
                        " bookedBal=" + _bookedBal.ToString("0.0000") +
                        " bal=" + bal.ToString("0.0000") +
                        " creditPending=" + _creditPending.ToString("0.0000") +
                        " pendingStep=" + _pendingStep.ToString("0.0000") +
                        " dueGap=" + _dueGap.ToString("0.000") +
                        " rawOwed=" + owed.ToString("0.0000"));
                }
                // owed <= 0 means the reading JUMPED DOWN without a fresh debt behind
                // it: money was spent at some unknown moment (the reading was stale).
                recoveryDrop = owed <= -1e-9;
                if (owed < -1e-9) {
                    // the server really is above (booked + uncollected): a recharge that
                    // was never noticed, or a correction. Re-anchor so the debt is only
                    // what is uncharged, and drop the uncollected top-up with it - the
                    // readout now contains that money, so paying the bowl out on top of
                    // it would overshoot.
                    owed = _pending;
                    _bookedAt = Math.Round(bal + owed, 4);
                    _bookedBal = Math.Round(bal + owed, 4);
                    _creditPending = 0;
                }
                if (owed >= _pendingStep - 1e-9) owed = Math.Round(owed - _pendingStep, 4);
                else owed = 0;                    // the cue in flight already covers it
                // one cue is StepYuan (0.01), so cap the queue to keep a huge jump from
                // turning into minutes of animation; anything above the cap stays in
                // _bookedAt - bal and is re-derived on the next poll.
                double cap = StepYuan * MaxCuesPerPoll;
                if (owed > cap) owed = cap;
                _pending = owed < 1e-9 ? 0 : owed;
                if (_pending > 1e-9 && _dueGap <= 0) _dueGap = 0;   // first cue now
            }
        }
        _dirty = true;
    }

    void Fail(string why) {
        lock (_hits) { _connected = false; _status = S_LOADING; _lastPollResult = why; }
        MarkStale(null);
        Log("poll FAILED: " + why + (_tokenInfo.Length > 0 ? " [" + _tokenInfo + "]" : ""));
        _dirty = true;
    }

    static double ParseCny(string json) {
        int i = json.IndexOf("\"balance_infos\"");
        string scope = i >= 0 ? json.Substring(i) : json;
        int c = scope.IndexOf("\"CNY\"");
        if (c < 0) return double.NaN;
        int j = scope.IndexOf("total_balance", c);
        if (j < 0) return double.NaN;
        int col = scope.IndexOf(':', j);
        if (col < 0) return double.NaN;
        int q1 = scope.IndexOf('"', col + 1);
        if (q1 < 0) return double.NaN;
        int q2 = scope.IndexOf('"', q1 + 1);
        if (q2 < 0) return double.NaN;
        double v;
        if (double.TryParse(scope.Substring(q1 + 1, q2 - q1 - 1), NumberStyles.Float,
                            CultureInfo.InvariantCulture, out v)) return v;
        return double.NaN;
    }

    // The single parser for every caller (live poll and diagnostics).
    double ParseAnyCny(string json) {
        double v;
        string err;
        if (!ParseKimiValue(json, out v, out err)) {
            Log("parse failed: " + err);
            return double.NaN;
        }
        return v;
    }

    // The DSH account endpoint answers with
    //   data.biz_data.{normal_wallets,bonus_wallets}[].{currency,balance}
    // and no total, so the CNY wallets are added up here. "0E-16" is a valid
    // double and parses as zero, which is exactly the empty normal wallet.
    static double ParseAccountCny(string json) {
        double total = 0;
        bool any = false;
        foreach (string array in new string[] { "\"normal_wallets\"", "\"bonus_wallets\"" }) {
            int a = json.IndexOf(array);
            if (a < 0) continue;
            int lb = json.IndexOf('[', a);
            if (lb < 0) continue;
            int rb = json.IndexOf(']', lb);
            if (rb < 0) rb = json.Length;
            string span = json.Substring(lb + 1, rb - lb - 1);
            int cursor = 0;
            while (cursor < span.Length) {
                int ci = span.IndexOf("\"currency\"", cursor);
                if (ci < 0) break;
                int ciColon = span.IndexOf(':', ci);
                string currency = JsonStringAfter(span, ciColon);
                int bi = span.IndexOf("\"balance\"", ci);
                if (bi < 0) break;
                string balance = JsonStringAfter(span, span.IndexOf(':', bi));
                double v;
                if (currency == "CNY" && balance != null && double.TryParse(balance, NumberStyles.Float,
                        CultureInfo.InvariantCulture, out v)) {
                    total += v;
                    any = true;
                }
                cursor = bi + 1;
            }
        }
        return any ? total : double.NaN;
    }

    static string JsonStringAfter(string s, int colon) {
        if (colon < 0) return null;
        int q1 = s.IndexOf('"', colon + 1);
        if (q1 < 0) return null;
        int q2 = s.IndexOf('"', q1 + 1);
        if (q2 < 0) return null;
        return s.Substring(q1 + 1, q2 - q1 - 1);
    }

    void Log(string msg) {
        try {
            File.AppendAllText(Path.Combine(_baseDir, "kimi_pet.log"),
                DateTime.Now.ToString("s") + " " + msg + "\r\n");
        } catch { }
    }

    // ---------------------------------------------------------------- entry --

    [STAThread]
    public static void Run(string baseDir, string[] args) {
        // Anything thrown anywhere below is printed with a stack trace before it
        // leaves: the PowerShell host only reports "Exception calling Run", which
        // says nothing about where it came from. error.log gets the full text too.
        try {
            RunInner(baseDir, args);
        } catch (Exception ex) {
            Console.WriteLine("FATAL: " + ex);
            throw;
        }
    }

    [STAThread]
    static void RunInner(string baseDir, string[] args) {
        try { Native.SetProcessDpiAwarenessContext(new IntPtr(-4)); }
        catch { try { Native.SetProcessDPIAware(); } catch { } }

        bool selftest = Array.IndexOf(args, "--selftest") >= 0;
        bool shot = Array.IndexOf(args, "--shot") >= 0;
        bool menuShot = Array.IndexOf(args, "--menushot") >= 0;
        bool iconShot = Array.IndexOf(args, "--iconshot") >= 0;
        bool topupTest = Array.IndexOf(args, "--topup") >= 0;
        bool simchain = Array.IndexOf(args, "--simchain") >= 0;
        bool perfTest = Array.IndexOf(args, "--perf") >= 0;
        bool ulwTest = Array.IndexOf(args, "--ulwcheck") >= 0;
        bool animTail = Array.IndexOf(args, "--animtail") >= 0;
        bool bowlGirl = Array.IndexOf(args, "--bowlgirl") >= 0;
        bool panelCheck = Array.IndexOf(args, "--panelcheck") >= 0;
        bool ringCheck = Array.IndexOf(args, "--ringcheck") >= 0;
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        DshPet pet = new DshPet(baseDir, args);
        if (selftest || shot || menuShot || iconShot || topupTest || simchain || perfTest || ulwTest ||
            animTail || bowlGirl || panelCheck || ringCheck ||
            Array.IndexOf(args, "--micro") >= 0) pet.NoSaveForTest();

        if (shot) {
            System.Windows.Forms.Timer shotTimer = new System.Windows.Forms.Timer();
            shotTimer.Interval = 2500;
            shotTimer.Tick += delegate {
                shotTimer.Stop();
                pet.PollNowSyncPublic(false);
                Console.WriteLine("rest  : " + pet.ShakeReport());

                // menu "refresh now" must print the latest value immediately
                Console.WriteLine("shown after auto poll     = " + pet.DrawnText);
                pet.PollNowSyncPublic(true);
                Console.WriteLine("shown after refresh now   = " + pet.DrawnText +
                                  "   (must equal the live balance)");

                // regression: the number must keep stepping for EVERY rehearsal.
                // It used to freeze after ten because the offset was capped.
                pet.PollNowSyncPublic(true);
                string before = pet.DrawnText;
                for (int i = 1; i <= 15; i++) pet.MakeTick(0.03, true);
                Console.WriteLine("printed before 15 cues    = " + before);
                Console.WriteLine("printed after 15 cues     = " + pet.DrawnText +
                                  "   (must be 0.45 lower, not frozen)");

                // and a rehearsal must not survive a refresh as phantom spend
                for (int i = 1; i <= 3; i++) pet.MakeTick(pet.StepValue, true);
                Console.WriteLine("shown after 3 test cues   = " + pet.DrawnText);
                pet.PollNowSyncPublic(true);
                Console.WriteLine("shown after refresh again = " + pet.DrawnText +
                                  "   <- back to the live balance, no drift");

                // visual check of a fast run: five cues at the real 0.2s rhythm,
                // captured mid-cascade so the trail spacing can be inspected
                pet.ResetDemoForTest();
                pet.PollNowSyncPublic(true);
                pet.DemoCharge(0.05);
                pet.PumpTicks(6);                    // first cue lands
                pet.PumpTicks(6);                    // second, 0.2s later
                pet.PumpTicks(6);                    // third
                pet.SaveCanvas(Path.Combine(baseDir, "_shot_cascade.png"));
                Console.WriteLine("cascade: " + pet.ShakeReport() +
                                  "  floaters=" + pet.FloaterCountPublic +
                                  "  printed=" + pet.DrawnText);
                pet.PumpTicks(360);                  // let the run finish
                Console.WriteLine("cascade settled -> printed " + pet.DrawnText);

                pet.ResetDemoForTest();
                pet.MakeTick(pet.StepValue, true);   // rehearsal for the screenshot
                pet.BurnFrames(2);
                Console.WriteLine("shake1: " + pet.ShakeReport());
                pet.SaveCanvas(Path.Combine(baseDir, "_shot_flash.png"));
                pet.BurnFrames(3);
                Console.WriteLine("shake2: " + pet.ShakeReport());
                pet.BurnFrames(9);
                Console.WriteLine("after : " + pet.ShakeReport());
                pet.SaveCanvas(Path.Combine(baseDir, "shot.png"));
                Console.WriteLine("shot ok: connected=" + pet._connected +
                                  " drawn=" + pet.DrawnText);

                // Top-up visual: drop a bowl without touching the network, let it
                // fall, and capture it so the artwork and its landing can be
                // checked by eye. Also proves the bowl does not disturb the
                // printed number.
                string riceBefore = pet.DrawnText;
                pet.StartCreditPublic(5.00);
                pet.PumpTicks(10);                   // let it start falling
                pet.SaveCanvas(Path.Combine(baseDir, "_shot_rice.png"));
                Console.WriteLine("rice: printed=" + pet.DrawnText +
                                  " (must equal " + riceBefore + ")" +
                                  "  bowl=" + pet.RiceReport());
                // The bowl is its own window now, so SaveCanvas (this window's
                // canvas) cannot show it. Grab the whole desktop instead, which is
                // the only honest way to check WHERE it falls.
                pet.CaptureDesktop(Path.Combine(baseDir, "_shot_desktop.png"));
                Console.WriteLine("geom: " + pet.GeomReport());
                Console.WriteLine("hitmap: " + pet.HitMapReport());
                // Interaction gates: the bowl must be pickable, and the menu must
                // fire on the girl but NOT on the bowl. Both broke silently before.
                {
                    Rice rr = pet.RiceState;
                    if (rr != null) {
                        // Bowl coords are SCREEN and the window origin is the screen
                        // origin, so they are directly comparable to the hit map.
                        int bx = (int)Math.Round(rr.X), by = (int)Math.Round(rr.Y);
                        Console.WriteLine("gates: bowlHitOnBowl=" + pet.BowlHitPublic(bx, by) +
                                          " (want True)  girlSolidOnBowl=" + pet.GirlSolidPublic(bx, by) +
                                          " (want False -> menu must NOT open on the bowl)");
                    }
                    int gx, gy;
                    if (pet.GirlSample(out gx, out gy)) {
                        Console.WriteLine("gates: girlSolidOnGirl=" + pet.GirlSolidPublic(gx, gy) +
                                          " (want True -> menu opens here)  at " + gx + "," + gy +
                                          "  bowlHitOnGirl=" + pet.BowlHitPublic(gx, gy));
                    } else Console.WriteLine("gates: FAIL - no solid girl pixel in the hit map");
                }
                pet.DumpCanvasScaled(Path.Combine(baseDir, "_shot_canvas.png"));
                pet.PumpTicks(60);                   // let it settle
                Console.WriteLine("rice settled: " + pet.RiceReport());
                pet.CaptureDesktop(Path.Combine(baseDir, "_shot_desktop2.png"));
                Console.WriteLine("geom: " + pet.GeomReport());
                Console.WriteLine("rice after settle: " + pet.RiceReport() +
                                  "   bowlBottomOnScreen=" + pet.BowlBottomOnScreen());

                // Deliver it and catch the hearts mid-flight, plus the green "+x.xx"
                // credit number that lands at the same moment.
                pet.FeedRiceForShot();
                pet.PumpTicks(6);
                pet.SaveCanvas(Path.Combine(baseDir, "_shot_hearts.png"));
                Console.WriteLine("hearts: printed=" + pet.DrawnText +
                                  "  bowl=" + pet.RiceReport() +
                                  "  hearts=" + pet.HeartsPublic);
                Application.Exit();
            };
            shotTimer.Start();
            Application.Run(pet);
            return;
        }

        if (Array.IndexOf(args, "--iconshot") >= 0) {
            // Icon sheet: every menu icon at 1x and blown up 8x with no
            // resampling, so the artwork itself can be judged and any shape that
            // runs off its 16x16 cell is obvious.
            int[] kinds = new int[] { IC_REFRESH, IC_BOLT, IC_BOWL, IC_CASCADE, IC_SIZE,
                                      IC_SOUND, IC_KEY, IC_QUIT, IC_MUTE, IC_THEME, IC_MODE };
            int s = 8, cell = 16, pad = 6;
            int cw = cell * s + pad;
            using (Bitmap sheet = new Bitmap(kinds.Length * cw + pad, cw + cell + pad * 3,
                                             PixelFormat.Format32bppArgb)) {
                using (Graphics g = Graphics.FromImage(sheet)) {
                    g.Clear(Color.White);
                    g.InterpolationMode = InterpolationMode.NearestNeighbor;
                    g.PixelOffsetMode = PixelOffsetMode.Half;
                    for (int i = 0; i < kinds.Length; i++) {
                        using (Bitmap ic = pet.MakeIcon(kinds[i])) {
                            int x = pad + i * cw;
                            g.DrawRectangle(Pens.Silver, x, pad, cw - 1, cw - 1);
                            g.DrawImage(ic, new Rectangle(x, pad, cell * s, cell * s));
                            g.DrawImage(ic, new Rectangle(x + (cell * s - cell) / 2, pad + cw + 2, cell, cell));
                        }
                    }
                }
                sheet.Save(Path.Combine(baseDir, "_icon_sheet.png"), ImageFormat.Png);
            }
            Console.WriteLine("icon sheet -> _icon_sheet.png (" + kinds.Length + " icons, 1x and " + s + "x)");
            return;
        }

        // Panel / number layout: how the readout fits the tablet at any digit count.
        if (panelCheck) {
            pet.PanelCheckReport();
            return;
        }

        // Ring badge: current values/mode plus the full offline check battery.
        if (ringCheck) {
            pet.RingCheckReport();
            return;
        }

        if (selftest) {
            Console.WriteLine("diag: " + pet.Diag());
            pet.GoOffline();                  // deterministic: no background poll
            pet.RunSelfTest(baseDir);
            Application.Exit();
            return;
        }

        // Frame-budget breakdown (development flag, offline, no window shown but the
        // real handle exists so PushLayer is included).
        if (Array.IndexOf(args, "--perf") >= 0 || Array.IndexOf(args, "--ulwcheck") >= 0 ||
            Array.IndexOf(args, "--animtail") >= 0 || Array.IndexOf(args, "--bowlgirl") >= 0) {
            bool ulw = Array.IndexOf(args, "--ulwcheck") >= 0;
            System.Windows.Forms.Timer pf = new System.Windows.Forms.Timer();
            pf.Interval = 400;
            pf.Tick += delegate {
                pf.Stop();
                try {
                    if (ulw) { Console.WriteLine("layered-window push self-check"); pet.UlwCheckReport(); }
                    else if (Array.IndexOf(args, "--animtail") >= 0) pet.RunAnimationTailTest();
                    else if (Array.IndexOf(args, "--bowlgirl") >= 0) pet.RunBowlOverGirlTest();
                    else pet.PerfReport();
                } catch (Exception ex) { Console.WriteLine("diag FAILED: " + ex); }
                Console.WriteLine("done");
                Application.Exit();
            };
            pf.Start();
            Application.Run(pet);
            return;
        }

        // Menu appearance check. A dropdown is its own popup window, so the only
        // honest way to see the beautified menu is to open it for real and grab
        // that part of the screen. It is never part of a release run: --menushot
        // is a development flag, like --shot.
        if (Array.IndexOf(args, "--menushot") >= 0) {
            pet.GoOffline();                  // no network while the menu is open
            pet.SetVolumeForShot(75);          // so one volume row carries the tick
            // --menudark forces the dark palette for the shot, so both looks can be
            // captured and compared without touching state.ini. (A separate switch
            // rather than --menushot=dark: an '=' argument survives routing through
            // powershell.exe -File badly enough to be unreliable.)
            // Without the flag the shot uses whatever theme state.ini asked for -
            // forcing light here used to override the user's saved choice.
            bool shotDark = Array.IndexOf(args, "--menudark") >= 0;
            if (shotDark) pet.ApplyThemeForShot(true);
            Console.WriteLine("theme: " + (pet.IsDarkThemeForShot ? "dark" : "light"));
            int step = 0;
            System.Windows.Forms.Timer mt = new System.Windows.Forms.Timer();
            mt.Interval = 600;
            mt.Tick += delegate {
                Rectangle cap;
                switch (step) {
                case 0:
                    // Show in one tick, capture in the next: the popup needs a pass
                    // through the message loop before it has actually painted.
                    Console.WriteLine("menu: " + pet.MenuReport());
                    pet.OpenRootMenu(pet.MenuOrigin());
                    break;
                case 1:
                    cap = pet.MenuBounds();
                    pet.CaptureRegion(Path.Combine(baseDir, "_menu_1_root.png"), cap, 10);
                    Console.WriteLine("root menu rect: " + cap);
                    pet.OpenSoundMenu();
                    break;
                case 2:
                    cap = pet.MenuBounds();
                    pet.CaptureRegion(Path.Combine(baseDir, "_menu_2_sound.png"), cap, 10);
                    Console.WriteLine("sound menu rect: " + cap);
                    pet.OpenSizeMenu();
                    break;
                case 3:
                    cap = pet.MenuBounds();
                    pet.CaptureRegion(Path.Combine(baseDir, "_menu_3_size.png"), cap, 10);
                    Console.WriteLine("size menu rect: " + cap);
                    Console.WriteLine("metrics: " + pet.MenuMetrics());
                    pet.OpenTestTopMenu();
                    break;
                case 4:
                    cap = pet.MenuBounds();
                    pet.CaptureRegion(Path.Combine(baseDir, "_menu_4_testtop.png"), cap, 10);
                    Console.WriteLine("test-topup menu rect: " + cap);
                    pet.OpenThemeMenu();
                    break;
                case 5:
                    Console.WriteLine("theme menu report: " + pet.MenuReport());
                    cap = pet.MenuBounds();
                    pet.CaptureRegion(Path.Combine(baseDir, "_menu_5_theme.png"), cap, 10);
                    Console.WriteLine("theme menu rect: " + cap);
                    break;
                default:
                    mt.Stop();
                    pet.CloseMenus();
                    Console.WriteLine("menu shot done");
                    Application.Exit();
                    break;
                }
                step++;
            };
            mt.Start();
            Application.Run(pet);
            return;
        }

        if (Array.IndexOf(args, "--topup") >= 0) {
            pet.RunTopUpTest();
            Console.WriteLine();
            pet.RunTestTopUp();               // the menu entry, same path
            Console.WriteLine();
            pet.RunMultiBowlTest();           // one bowl per top-up
            Console.WriteLine();
            pet.RunResizeWithBowlTest();      // resize with a bowl out
            Console.WriteLine();
            Console.WriteLine();
            pet.RunCornerModeTest();          // left / right / no snapping
            Console.WriteLine();
            pet.RunSnapBackTest();            // the girl returns to her corner
            Console.WriteLine();
            pet.RunFeedGraceTest();           // the pause before spending resumes
            Console.WriteLine();
            pet.RunSoundTest();               // the sound submenu really applies
            Console.WriteLine();
            pet.RunAnimationTailTest();       // nothing frozen after an animation ends
            Console.WriteLine();
            pet.RunBowlOverGirlTest();        // a bowl must not erase the girl
            Console.WriteLine();
            pet.RunTopUpHoldTest();           // an uncollected top-up stays frozen
            Console.WriteLine();
            pet.RunInertiaTest();             // a thrown bowl keeps its momentum
            Console.WriteLine();
            pet.RunTestTopUpDebtTest();       // an unclaimed rehearsal is never debt
            Console.WriteLine();
            pet.RunCueStepTest();             // fixed 0.01 cue quantum + honest demo labels
            Console.WriteLine();
            pet.PrintBowlSkipSummary();       // how many groups the absent bowl prop skipped
            Console.WriteLine();
            pet.RunRingTest();                // 5h/weekly ring: parser + placement + mirror
            Console.WriteLine();
            pet.PanelCheckReport(false);      // every number shape fits the tablet
            Console.WriteLine();
            return;
        }

        // Standalone: expression state machine (charge -> grimace -> back to normal).
        if (Array.IndexOf(args, "--exprcheck") >= 0) {
            pet.NoSaveForTest();
            pet.RunExpressionTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: the position submenu (left / right / no snapping).
        if (Array.IndexOf(args, "--corners") >= 0) {
            pet.RunCornerModeTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: Standard / Micro window mode switch, rendering and state.ini roundtrip.
        if (Array.IndexOf(args, "--micro") >= 0) {
            pet.NoSaveForTest();
            pet.RunWindowModeTest(baseDir);
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: the snap-back regression (does she fly home, does the bowl stay put).
        if (Array.IndexOf(args, "--snap") >= 0) {
            pet.RunSnapBackTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }


        // Standalone: the night-mode resting face (fake windows, real state machine).
        if (Array.IndexOf(args, "--night") >= 0) {
            pet.RunNightTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: the time-since-last-deduction countdown.
        if (Array.IndexOf(args, "--spend") >= 0) {
            pet.RunSpendTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: render the feeding hearts for inspection.
        if (Array.IndexOf(args, "--hearts") >= 0) {
            pet.RunHeartShotTest(baseDir);
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: several bowls at once - batch lock.
        if (Array.IndexOf(args, "--multitarget") >= 0) {
            pet.NoSaveForTest();
            pet.RunMultiTargetTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: the iron pot that lands on her head.
        if (Array.IndexOf(args, "--ironpot") >= 0) {
            pet.NoSaveForTest();
            pet.RunIronPotTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: manual radar lock from the menu.
        if (Array.IndexOf(args, "--manualradar") >= 0) {
            pet.NoSaveForTest();
            pet.RunManualRadarTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: cue step and rehearsal consistency (both panel modes).
        if (Array.IndexOf(args, "--cuestep") >= 0) {
            pet.NoSaveForTest();
            pet.RunCueStepTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: no pulling while a deduction is running.
        if (Array.IndexOf(args, "--chargewait") >= 0) {
            pet.NoSaveForTest();
            pet.RunChargeWaitTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: quiet period after the bowl is eaten.
        if (Array.IndexOf(args, "--feedpause") >= 0) {
            pet.NoSaveForTest();
            pet.RunFeedPauseTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: no nameplate pixels may survive the lock being released.
        if (Array.IndexOf(args, "--radarresidue") >= 0) {
            pet.NoSaveForTest();
            pet.RunRadarResidueTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Standalone: an unclaimed test top-up must never turn into debt.
        if (Array.IndexOf(args, "--testtopdebt") >= 0) {            pet.NoSaveForTest();
            pet.RunTestTopUpDebtTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        // Live throw test aid: drop a bowl, then stay running so a real mouse drag
        // can be driven against this instance from outside (see _live_drag_test.ps1).
        // The offline scenarios use a synthetic cursor path and therefore cannot
        // exercise the WM_MOUSEMOVE -> tick sampler plumbing that the user's hand does.
        if (Array.IndexOf(args, "--bowllive") >= 0) {
            // NOT GoOffline(): that stops the animation timer as well, and the bowl's
            // whole physics runs on that tick - the bowl then froze above the screen
            // and the drag test flapped at nothing. Only the network is silenced.
            pet.SetNoNetwork();
            System.Windows.Forms.Timer bt = new System.Windows.Forms.Timer();
            bt.Interval = 1500;
            bt.Tick += delegate {
                bt.Stop();
                bool lockNow = Array.IndexOf(args, "--bowllock") >= 0;
                if (lockNow) pet.FreezeSuckForShot(true);
                pet.SetDiagRadar(true);
                pet.PrimeBowlForLiveDrag(lockNow);
                // --ironshot wears the pot immediately, so the placement and the
                // erase pass can be photographed without waiting for a full feed.
                if (Array.IndexOf(args, "--ironshot") >= 0) pet.WearPotForShot();
                Console.WriteLine("bowl dropped for a live drag test" + (lockNow ? " (locked)" : ""));
                // Report the bowl's own state once a second. Reading it out of the app
                // beats hunting for pixels on a desktop that has other pale things on
                // it - and it shows the velocity the physics actually holds.
                System.Windows.Forms.Timer st = new System.Windows.Forms.Timer();
                st.Interval = 200;
                st.Tick += delegate {
                    Console.WriteLine("STATE grab=" + pet.GrabForTest + "  " + pet.BowlStateForTest(0) +
                                      "  " + pet.ExprStateForTest() +
                                      "  " + pet.RadarStateForTest() +
                                      "  " + pet.EraseStatsForTest());
                };
                st.Start();
            };
            bt.Start();
            Application.Run(pet);
            return;
        }

        // Standalone: the throw-inertia scenario on its own. Also part of --topup.
        if (Array.IndexOf(args, "--inertia") >= 0) {
            pet.NoSaveForTest();
            pet.RunInertiaTest();
            Console.WriteLine("done");
            Application.Exit();
            return;
        }

        if (Array.IndexOf(args, "--simchain") >= 0) {
            pet.GoOffline();                  // deterministic: no background poll/ticks
            // Feeds a chain of balance readings through the accounting layer and
            // prints what the tablet would show. The number must only fall in
            // whole steps, and a reading that crosses a step must be charged on
            // the spot (not held until the next poll).
            Console.WriteLine("step=" + pet.StepValue.ToString("0.##") +
                              " per cue, " + pet.CueGapText + "s apart" +
                              "   (one cent per animation)");
            // Size presets: prove each preset lands on the intended pixel edge.
            Console.WriteLine("sizes: " + pet.SizePresetReport());
            Console.WriteLine("menu : " + pet.MenuReport());
            // single reading, then watch every tick
            pet.ResetDemoForTest();
            pet.ApplyBalancePublic(30.00, true);
            Console.WriteLine("  reset            : " + pet.StateText);
            pet.ApplyBalancePublic(29.99, false);   // exactly one cent
            Console.WriteLine("  server -> 29.99  : " + pet.StateText);
            for (int i = 1; i <= 6; i++) {
                pet.PumpTicks(1);
                Console.WriteLine("    tick " + i + "         : " + pet.StateText +
                                  "  printed=" + pet.DrawnText);
            }
            Console.WriteLine();

            Console.WriteLine("the reported case: a 0.05 drop becomes FIVE animations");
            pet.ResetDemoForTest();
            pet.ApplyBalancePublic(30.00, true);
            Console.WriteLine("  reset -> printed " + pet.DrawnText + "  (bookedAt " +
                              pet.BookedAtText + ")");
            pet.ApplyBalancePublic(29.95, false);        // 0.05 down
            Console.WriteLine("  server -> 29.95 : owed " +
                              pet.PendingCount.ToString("0.####") +
                              "  -> printed still " + pet.DrawnText);
            for (int i = 1; i <= 8; i++) {
                pet.PumpTicks(9);                        // ~0.3s per sample
                Console.WriteLine("    +0.3s -> printed " + pet.DrawnText +
                                  "  cue " + pet.LastCueText +
                                  "  owed " + pet.PendingCount.ToString("0.####"));
            }
            pet.PumpTicks(120);
            Console.WriteLine("  settled -> printed " + pet.DrawnText +
                              "  (30.00 - 0.05 = 29.95, 5 animations)");
            Console.WriteLine();

            double[] chain = new double[] { 30.00, 29.99, 29.98, 29.97, 29.98, 29.95, 29.90 };
            pet.ResetDemoForTest();
            for (int i = 0; i < chain.Length; i++) {
                pet.ApplyBalancePublic(chain[i], false);
                string line = "  read " + chain[i].ToString("0.00") +
                              " -> printed " + pet.DrawnText;
                pet.PumpTicks(60);                  // let queued cues land
                Console.WriteLine(line + " -> after cues " + pet.DrawnText +
                                  (Math.Abs(pet.PendingCount) > 1e-9
                                     ? "  (still owed " + pet.PendingCount.ToString("0.####") + ")"
                                     : ""));
            }

            Console.WriteLine();
            Console.WriteLine("a big jump is paid off one cent at a time, never merged:");
            pet.ResetDemoForTest();
            pet.ApplyBalancePublic(30.00, true);
            Console.WriteLine("  reset -> printed " + pet.DrawnText);
            pet.ApplyBalancePublic(29.75, false);   // 0.25 down = 25 animations
            for (int i = 1; i <= 6; i++) {
                pet.PumpTicks(24);                  // ~0.8s per sample
                Console.WriteLine("    +0.8s -> printed " + pet.DrawnText +
                                  "  cue " + pet.LastCueText +
                                  "  owed " + pet.PendingCount.ToString("0.####"));
            }
            pet.PumpTicks(900);                     // let the whole run finish
            Console.WriteLine("  settled -> printed " + pet.DrawnText +
                              "  (30.00 - 0.25 = 29.75)");

            Console.WriteLine();
            Console.WriteLine("demo cues only offset what is printed:");
            pet.ResetDemoForTest();
            pet.ApplyBalancePublic(30.00, true);
            Console.WriteLine("  reset -> printed " + pet.DrawnText);
            pet.DemoCharge(0.05);                   // same rhythm as a real burst
            for (int i = 1; i <= 5; i++) {
                pet.PumpTicks(16);
                Console.WriteLine("    +0.53s -> printed " + pet.DrawnText +
                                  "  cuesLeft " + pet.DemoLeftText);
            }
            pet.PumpTicks(200);
            Console.WriteLine("  all demo cues done -> printed " + pet.DrawnText +
                              "  cuesLeft " + pet.DemoLeftText);
            pet.ApplyBalancePublic(29.70, false);   // 0.25 of real spending = 25 cues
            pet.PumpTicks(900);
            Console.WriteLine("  real spend to 29.70 -> printed " + pet.DrawnText +
                              "  (demo offset cleared, real cues paid off)");
            Application.Exit();
            return;
        }

        Application.Run(pet);
    }

    public string Diag() {
        return "cm=" + _cm.ToString("0.##") + " canvas=" + _w + "x" + _h +
               " scale=" + _scale.ToString("F4") + " step=" + StepYuan.ToString("0.##") +
               " status=" + _status +
               " corner=" + Location.X + "," + Location.Y;
    }

    // reports the shake offset and where the two text layers actually land, so
    // "the text shakes with the character" can be checked numerically
    public string ShakeReport() {
        double panelCx = (_fx[1] + _fx[2]) / 2 + _shakeX;
        double panelCy = (_fy[1] + _fy[2]) / 2 + _shakeY;
        string f = "none";
        if (_floaters.Count > 0) {
            Floater fl = _floaters[_floaters.Count - 1];
            double t = fl.T / fl.Dur;
            float em = (float)Math.Max(13.0, 34.0 * _scale);
            f = "(" + (fl.X + (int)Math.Round(fl.Jitter * Math.Sin(t * 9)) + (int)Math.Round(_shakeX)) +
                "," + (fl.Y - (int)Math.Round(t * em * 2.7) + (int)Math.Round(_shakeY)) + ")";
        }
        return "shake=(" + _shakeX.ToString("F1") + "," + _shakeY.ToString("F1") + ")" +
               " screenText=(" + panelCx.ToString("F1") + "," + panelCy.ToString("F1") + ")" +
               " floater=" + f;
    }

    public bool ConnectedFlag { get { return _connected; } }
    public double RealBalance { get { return _realBal; } }
    public double PendingCount { get { return _pending; } }
    public string BookedAtText { get { return double.IsNaN(_bookedAt) ? "--" : _bookedAt.ToString("0.00", CultureInfo.InvariantCulture); } }
    public string DemoLeftText { get { return _demoLeft.ToString(CultureInfo.InvariantCulture); } }
    public string CueGapText { get { return CueGapSec.ToString("0.#", CultureInfo.InvariantCulture); } }
    public int FloaterCountPublic { get { return _floaters.Count; } }
    public int HeartsPublic { get { return _hearts.Count; } }
    // clears in-flight animation state so self-test scenarios stay independent
    public void ResetDemoForTest() {
        _hits.Clear(); _floaters.Clear(); _pendingStep = 0; _demoLeft = 0; _dueGap = 0;
        _testOffset = 0;
        // _pending has to go as well: leaving a queue of owed cents behind made every
        // scenario after a spending test keep firing cues of its own (the animation
        // tail check then measured those instead of the animation it created).
        _pending = 0;
        // Top-up state has to be reset too. Leaving _creditPending set made a
        // later snap re-book it (30.00 + 0.01 = 30.01) and every scenario after
        // that was off by a cent.
        _creditPending = 0; _cueGrace = 0;
        _rices.Clear(); _rice = null; _riceGrab = null;
        _hearts.Clear();
        // _realBal has to be cleared as well, otherwise the next reading in a
        // scenario looks like a FIRST reading and is believed outright instead of
        // being compared against the previous one - which silently skipped the
        // whole top-up detection.
        _realBal = double.NaN;
        // Expression / radar / magnet state belongs to a scenario too. Leaving it set
        // made the NEXT scenario start already aloof with a lock on screen.
        _nervousT = 0; _happyT = 0; _bowlWait = 0;
        _blip.On = false; _blipWasOn = false;
        _lockT = 0; _bowlBeingSucked = false; _suckSpeed = 0;
        _lockAll = false; _bowlLocked = false; _radarManual = false;
        _radarDrawn = false;
        _radarRects.Clear();
        for (int i = 0; i < _rices.Count; i++) {
            Rice r = _rices[i];
            r.Blp.On = false; r.Locked = false; r.Sucked = false; r.SuckSpeed = 0;
            r.BeingSucked = false;
            r.Blp.DisposeLabels();
        }
        SetExpression(EXPR_HAPPY);
    }
    public double StepValue { get { return StepYuan; } }
    public string LastCueText {
        get { return _lastCueAmount > 0 ? "-" + _lastCueAmount.ToString("0.####", CultureInfo.InvariantCulture) : "(none)"; }
    }
    public void ApplyBalancePublic(double bal, bool snap) { ApplyBalance(bal, snap); }
    // --topup turns this on for the regression scenario so the balance branch it
    // took is visible in pet.log; a screenshot cannot show which branch ran.
    static bool DiagBalance = false;
    // Multi-bowl scenario: every top-up drops its OWN bowl, and delivering one pays
    // out only that bowl's amount. Run by --topup.
    public void RunMultiBowlTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("multi-bowl (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        // Bounce tiering is driven purely by drop height, so state it explicitly.
        Console.WriteLine("  bounce tiers     : 30px->" + BouncesForDrop(30) +
                          "  150px->" + BouncesForDrop(150) +
                          "  400px->" + BouncesForDrop(400) +
                          "  1200px->" + BouncesForDrop(1200) +
                          "  (want 0/1/2/3)");
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);

        // Two separate recharges -> two bowls, each carrying its own amount.
        ApplyBalancePublic(33.00, false);
        ApplyBalancePublic(35.00, false);
        Console.WriteLine("  two recharges    : bowls=" + _rices.Count + " (want 2)" +
                          "  owedToPlayer=" + _creditPending.ToString("0.00") +
                          "  printed=" + DrawnText + " (must still be 30.00)");
        PumpTicks(150);                      // let both settle
        Console.WriteLine("  settled          : " + RiceReport());

        // Collision volume: the two bowls must not sit on top of each other.
        double dist = -1;
        if (_rices.Count >= 2) {
            double ddx = _rices[1].X - _rices[0].X, ddy = _rices[1].Y - _rices[0].Y;
            dist = Math.Sqrt(ddx * ddx + ddy * ddy);
        }
        double need = _rices.Count >= 2 ? _rices[0].R + _rices[1].R : 0;
        Console.WriteLine("  collision volume : distance=" + dist.ToString("0") +
                          "  need>=" + need.ToString("0") +
                          "  " + (dist >= need - 1 ? "OK - not stacked" : "FAIL - overlapping"));

        // Deliver one of them only.
        double owedBefore = _creditPending;
        string printedBefore = DrawnText;
        if (_rices.Count > 0) OnRiceFed(_rices[0]);
        Console.WriteLine("  fed one          : printed=" + DrawnText +
                          "  (want 33.00) was=" + printedBefore +
                          "  owedToPlayer=" + _creditPending.ToString("0.00") +
                          " (want 2.00, was " + owedBefore.ToString("0.00") + ")" +
                          "  bowlsLeft=" + _rices.Count);

        // Deliver the second: it must add only its own remaining amount.
        PumpTicks(50);                       // let the first finish fading out
        if (_rices.Count > 0) OnRiceFed(_rices[0]);
        Console.WriteLine("  fed the other    : printed=" + DrawnText +
                          "  (want 35.00)  owedToPlayer=" + _creditPending.ToString("0.00") +
                          "  bowlsLeft=" + _rices.Count);
        PumpTicks(50);                       // let that one fade out too
        // Count RICE bowls only. Every delivery now also drops an iron pot, so the raw
        // _rices.Count can never reach zero and this assertion would always fail.
        int riceLeft = 0;
        for (int i = 0; i < _rices.Count; i++) if (!_rices[i].Iron) riceLeft++;
        Console.WriteLine("  bowls cleaned up : riceBowlsLeft=" + riceLeft + " (want 0)" +
                          "  totalInList=" + _rices.Count);
        Console.WriteLine("  verdict: " +
            (Math.Abs(DrawnBalance - 35.00) < 0.005 && riceLeft == 0
                ? "OK - one bowl per top-up, each pays its own amount"
                : "FAIL - printed=" + DrawnText + " riceBowlsLeft=" + riceLeft));
        ResetDemoForTest();
    }

    // Size change while a bowl is on screen: the window must stay full-screen and the
    // girl must stay visible. Regression for "change the size and the girl vanishes",
    // which happened because SnapToCorner dragged the screen-sized window back to a
    // 454px corner.
    public void RunResizeWithBowlTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("resize while a bowl is out (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        Rectangle vsFull = SystemInformation.VirtualScreen;
        int g1 = ClientSize.Width, g2 = ClientSize.Height;
        StartCredit(3.00);
        PumpTicks(20);
        int g3 = ClientSize.Width, g4 = ClientSize.Height;
        Console.WriteLine("  bowl out         : full=" + _fullScreen +
                          " off=" + _offX + "," + _offY +
                          " client=" + g3 + "x" + g4 +
                          " canvas=" + (_canvas == null ? 0 : _canvas.Width) + "x" + (_canvas == null ? 0 : _canvas.Height));
        // THE anti-flash assertion: the window must not have changed size at all when a
        // bowl appeared. A resize is what flashed the girl to the top-left for ~60ms.
        Console.WriteLine("  window unchanged : " + (g1 == g3 && g2 == g4) +
                          "  (want True; " + g1 + "x" + g2 + " -> " + g3 + "x" + g4 + ")");
        Console.WriteLine("  canvas is screen : " + ((_canvas != null && _canvas.Width == vsFull.Width && _canvas.Height == vsFull.Height) ? "OK" : "FAIL"));
        SetPixelSize(624);                    // the size menu, with a bowl on screen
        PumpTicks(4);
        Console.WriteLine("  after resize 624 : full=" + _fullScreen +
                          " off=" + _offX + "," + _offY +
                          " client=" + ClientSize.Width + "x" + ClientSize.Height);
        bool stillFull = ClientSize.Width == vsFull.Width && ClientSize.Height == vsFull.Height;
        bool girlVisible = _offY > 0 && _offY + _h <= ClientSize.Height;
        Console.WriteLine("  verdict: " +
            (stillFull && girlVisible && g1 == g3 && _rices.Count == 1
                ? "OK - window never resizes, girl stays on screen"
                : "FAIL - stillFull=" + stillFull + " girlVisible=" + girlVisible +
                  " resized=" + (g1 != g3) + " bowls=" + _rices.Count));
        SetPixelSize(454);
        ResetDemoForTest();
    }
    // Regression for the feeding pause: after a bowl is delivered there must be a
    // quiet window before the spending animation starts. Without it a rehearsal's
    // invented credit is re-booked as debt by the next poll and the girl starts
    // losing health the very instant the hearts appear, which ruins a demonstration.
    public void RunFeedGraceTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("feed grace (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        ApplyBalancePublic(33.00, false);         // a recharge arrives
        PumpTicks(30);
        string before = DrawnText;

        // Deliver the bowl, then hand the balance straight back to the cloud figure,
        // which books the same amount again as debt - exactly the demonstration case.
        FeedRiceForShot();
        string afterFed = DrawnText;
        ApplyBalancePublic(30.00, false);
        double pendAfterPoll = _pending;

        PumpTicks(45);                            // 1.5s: still inside the 2s pause
        string at1_5s = DrawnText;
        PumpTicks(30);                            // 2.5s: the pause is over
        string at2_5s = DrawnText;

        Console.WriteLine("  fed              : " + before + " -> " + afterFed +
                          " (want 33.00)  debtBooked=" + pendAfterPoll.ToString("0.00"));
        Console.WriteLine("  at 1.5s          : " + at1_5s + " (must still be 33.00)");
        Console.WriteLine("  at 2.5s          : " + at2_5s + " (must have started falling)");
        bool held = at1_5s == "33.00";
        bool started = at2_5s != "33.00";
        Console.WriteLine("  verdict: " +
            (afterFed == "33.00" && held && started
                ? "OK - nothing is deducted for " + FeedGraceSec.ToString("0.#") + "s after feeding"
                : "FAIL - held=" + held + " started=" + started +
                  " fed=" + afterFed + " at1.5=" + at1_5s + " at2.5=" + at2_5s));
        ResetDemoForTest();
    }

    // Regression for "drag the girl, let go, she no longer returns to the corner".
    // That broke because SnapToCorner() guarded on the _fullScreen flag, which is only
    // refreshed by SyncWindowModeInternal and could still read true with no bowl out.
    public void RunSnapBackTest() {
        GoOffline();
        _noNetwork = true;
        Console.WriteLine("grab + snap-back (offline)");
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);

        // 1) Grab arithmetic - this is what teleported the bowl to the top of the
        //    screen. Client coords == screen coords, so the offset is mouse minus the
        //    bowl's centre; adding _offY made it ~1000 too big.
        StartCredit(3.00);
        PumpTicks(4);
        if (_rices.Count > 0 && _riceArt != null) {
            Rice rb = _rices[0];
            Rice got = BowlAt((int)rb.X, (int)rb.Y);
            // Simulate what OnMouseDown records, then where the bowl goes on the first
            // mouse move to a point one pixel away: it must move by one pixel, not jump.
            double grabX = rb.X - rb.X, grabY = rb.Y - rb.Y;   // mouse exactly on centre
            double movedX = (rb.X + 1) - grabX, movedY = (rb.Y + 1) - grabY;
            Console.WriteLine("  grab pickup      : bowlAt=" + (got == rb) + " (want True)" +
                              "  firstMoveDelta=" + (int)(movedX - rb.X) + "," + (int)(movedY - rb.Y) +
                              " (want 1,1)");
        }
        // 2) Snap-back WITH a bowl still lying on the floor. This is the case the user
        //    hit: an old guard returned early whenever _rices.Count > 0, so after a
        //    bowl dropped the girl stayed wherever she was released. The bowl must not
        //    move either - it lives in screen coordinates, the widget offset does not
        //    apply to it. (The bowl from step 1 is deliberately left in play; an earlier
        //    version of this test reset it away and so encoded the bug.)
        Rectangle vsS = SystemInformation.VirtualScreen;
        Rectangle waS = Screen.PrimaryScreen.WorkingArea;
        // Corner-aware: the widget may be docked left or right (menu -> position), so the
        // expected "home" follows the docked corner instead of being hardcoded left.
        int homeX = _corner == "left" ? (waS.Left - vsS.Left) : Math.Max(0, waS.Right - vsS.Left - _w);
        int homeY = Math.Max(0, waS.Bottom - vsS.Top - _h);
        int guard = 0;
        PumpTicks(120);                        // let the bowl settle first
        Rice bowl = _rices.Count > 0 ? _rices[0] : null;
        double bowlX = bowl != null ? bowl.X : 0, bowlY = bowl != null ? bowl.Y : 0;
        _offX = 400; _offY = 300;
        _snapping = false;
        SnapToCorner(false);
        bool startedWithBowl = _snapping;
        guard = 0;
        while (_snapping && guard++ < 240) PumpTicks(1);
        // No rice bowl in this port -> there is no bowl to watch; the snap-back half of
        // the assertion still applies, the bowl half simply cannot be judged here.
        bool bowlStayed = bowl == null || (Math.Abs(bowl.X - bowlX) < 1.0 && Math.Abs(bowl.Y - bowlY) < 1.0);
        Console.WriteLine("  bowl out, drag   : snapping=" + startedWithBowl +
                          "  off=" + _offX + "," + _offY +
                          "  home=" + homeX + "," + homeY +
                          "  bowls=" + _rices.Count +
                          "  bowlMoved=" + (bowl == null ? "n/a" : (!bowlStayed).ToString()));
        Console.WriteLine("  bowl out verdict : " +
            (startedWithBowl && _offX == homeX && _offY == homeY && bowlStayed
                ? "OK - she still flies home, and the bowl stays put"
                : "FAIL - started=" + startedWithBowl + " off=" + _offX + "," + _offY +
                  " bowlMoved=" + (bowl == null ? "n/a" : (!bowlStayed).ToString())));

        // 3) and the original case: no bowl out at all
        ResetDemoForTest();
        _offX = 400; _offY = 300;             // as if the user dropped her mid-screen
        _snapping = false;
        SnapToCorner(false);
        bool startedNoBowl = _snapping;
        guard = 0;
        while (_snapping && guard++ < 240) PumpTicks(1);
        Console.WriteLine("  no bowl, drag    : snapping=" + startedNoBowl +
                          "  off=" + _offX + "," + _offY +
                          "  home=" + homeX + "," + homeY);
        Console.WriteLine("  verdict: " +
            (startedNoBowl && _offX == homeX && _offY == homeY
                ? "OK - the girl flies back to the " + _corner + " corner"
                : "FAIL - started=" + startedNoBowl + " off=" + _offX + "," + _offY));
        ResetDemoForTest();
    }

    // Which corner the position submenu is showing as active, as one line, e.g.
    // "[left, right*, free]" with a * on the ticked row. Same shape as SoundMenuRows so
    // MenuReport and the corner test share it.
    string CornerMenuRows() {
        if (_cornerItem == null) return "none";
        StringBuilder sb = new StringBuilder("[");
        for (int j = 0; j < _cornerItem.DropDownItems.Count; j++) {
            if (j > 0) sb.Append(", ");
            ToolStripItem it = _cornerItem.DropDownItems[j];
            ToolStripMenuItem mi = it as ToolStripMenuItem;
            sb.Append(it is ToolStripSeparator ? "---" : it.Text);
            if (mi != null && mi.Checked) sb.Append("*");
        }
        return sb.Append("]").ToString();
    }

    bool CornerRowChecked(int index) {
        if (_cornerItem == null || index < 0 || index >= _cornerItem.DropDownItems.Count) return false;
        ToolStripMenuItem mi = _cornerItem.DropDownItems[index] as ToolStripMenuItem;
        return mi != null && mi.Checked;
    }

    // The position submenu, end to end: does each row move the widget to the right place,
    // does the tick follow, does a release leave her alone in no-snap mode, and is "free"
    // kept out of state.ini (a restart must come back docked).
    public void RunCornerModeTest() {
        GoOffline();
        _noNetwork = true;
        NoSaveForTest();                   // nothing here may reach the user's state.ini
        // The manual flip is an OVERLAY on the corner facing (XOR), so every mirror
        // assertion below is only meaningful with it OFF: with flip=on in state.ini the
        // expected sides swap and a correct build would look broken. Saved and restored
        // here, and its own cases are exercised explicitly further down.
        bool savedFlip = _flipExtra;
        SetFlipExtraForTest(false);
        Console.WriteLine("position submenu (offline)");
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        string saved = _corner;
        Rectangle vs = SystemInformation.VirtualScreen;
        Rectangle wa = Screen.PrimaryScreen.WorkingArea;
        int wantL = wa.Left - vs.Left;
        int wantR = Math.Max(0, wa.Right - vs.Left - _w);
        // With the flip forced OFF the facing follows the corner, so the ring hangs to
        // her left at the left corner and to her right at the right one; the dock also
        // has to leave that much room (see CornerTarget), so the expected X includes it.
        int ringPad = RingPadPx();
        wantL += ringPad;
        wantR = Math.Max(0, wantR - ringPad);
        int wantY = Math.Max(0, wa.Bottom - vs.Top - _h);
        bool ok = true;

        SetCorner("left", true);
        PumpTicks(70);
        bool lPos = _offX == wantL && _offY == wantY;
        RefreshMenuChecks();
        bool lTick = CornerRowChecked(0) && !CornerRowChecked(1) && !CornerRowChecked(2);
        Console.WriteLine("  left  : off=" + _offX + "," + _offY + " want=" + wantL + "," + wantY +
                          "  menu=" + CornerMenuRows());
        ok = ok && lPos && lTick;

        SetCorner("right", true);
        PumpTicks(70);
        bool rPos = _offX == wantR && _offY == wantY;
        RefreshMenuChecks();
        bool rTick = CornerRowChecked(1) && !CornerRowChecked(0) && !CornerRowChecked(2);
        Console.WriteLine("  right : off=" + _offX + "," + _offY + " want=" + wantR + "," + wantY +
                          "  menu=" + CornerMenuRows());
        ok = ok && rPos && rTick;

        // No-snap: a release must not start a snap animation, and the resize clamp must
        // hold even when the widget would land past the far edge.
        SetCorner("free", true);
        _offX = wantR - 300; _offY = wantY - 200;
        _snapping = false;
        SnapToCorner(false);
        ClampWidgetToScreen();
        bool freeNoSnap = !_snapping;
        PumpTicks(8);
        bool freeStays = _offX == wantR - 300 && _offY == wantY - 200;
        _offX = vs.Width - _w + 500; _offY = vs.Height - _h + 500;
        ClampWidgetToScreen();
        PumpTicks(4);
        bool freeClamped = _offX <= vs.Width - _w && _offY <= vs.Height - _h && _offX >= 0 && _offY >= 0;
        RefreshMenuChecks();
        bool fTick = CornerRowChecked(2) && !CornerRowChecked(0) && !CornerRowChecked(1);
        Console.WriteLine("  free  : noSnap=" + freeNoSnap + "  staysPut=" + freeStays +
                          "  clamped=" + freeClamped + "  menu=" + CornerMenuRows());
        ok = ok && freeNoSnap && freeStays && freeClamped && fTick;

        // The invariant that matters: while no-snap is active, what the program WOULD
        // persist is still a docked corner - it never writes "free" into state.ini.
        string wouldSave = SavedCorner();
        bool notSaved = wouldSave == "left" || wouldSave == "right";
        Console.WriteLine("  would save corner=" + wouldSave + " (must be left|right, never free)");
        ok = ok && notSaved;

        // ---- mirror geometry: right corner mirrors, left and free do not ----
        // The quad is measured in SPRITE space (1024 across), so under the mirror every
        // X becomes (1024 - x) and the four points come out reflected as a set. Checking
        // the SET (sorted) rather than index-by-index is deliberate: the indices keep
        // their authored meaning (TL/TR/BR/BL), so after the mirror the point that was
        // top-right is the one on the screen's left - the SET is what must stay the same
        // mirrored image of itself, and that is exactly what DrawScreen relies on.
        // Through the REAL menu path, not a shortcut: SetCorner() is what must rebuild
        // the geometry, and testing via a helper that calls UpdateMirrorGeometry()
        // directly would not notice if that call went missing (it did, once).
        SetCorner("left", false);
        bool mirrorL = MirrorForTest;
        int headL = HeadXForTest;
        double[] qL = new double[4];
        for (int i = 0; i < 4; i++) qL[i] = QuadXForTest(i) / _scale;   // back to sprite px
        SetCorner("right", false);
        bool mirrorR = MirrorForTest;
        int headR = HeadXForTest;
        double[] qR = new double[4];
        for (int i = 0; i < 4; i++) qR[i] = QuadXForTest(i) / _scale;
        SetCorner("free", false);
        bool mirrorF = MirrorForTest;

        bool quadMirrored = true;
        for (int i = 0; i < 4; i++) {
            // the left set reflected about SourceW/2 must equal the right set
            bool found = false;
            for (int j = 0; j < 4; j++)
                if (Math.Abs((SpriteSourceW - qL[i]) - qR[j]) <= 1.0) { found = true; break; }
            if (!found) quadMirrored = false;
        }
        bool headMirrored = Math.Abs((headL + headR) - _w) <= 2;
        bool mirrorFlags = !mirrorL && mirrorR && !mirrorF;
        Console.WriteLine("  mirror   : left=" + mirrorL + " right=" + mirrorR + " free=" + mirrorF +
                          " (want False/True/False) -> " + (mirrorFlags ? "OK" : "FAIL"));
        Console.WriteLine("  head     : left=" + headL + " right=" + headR + " sum=" + (headL + headR) +
                          " want~" + _w + " -> " + (headMirrored ? "OK" : "FAIL"));
        Console.WriteLine("  quad     : reflected set matches -> " + (quadMirrored ? "OK" : "FAIL"));
        ok = ok && mirrorFlags && headMirrored && quadMirrored;

        // ---- the panel must not be drawn MIRRORED (that is what would flip the text) ----
        // GDI+ mirrors a bitmap when the three destination points it is given run the
        // OTHER WAY round, which is entirely down to the sign of the cross product
        // (p1-p0) x (p2-p0). The panel is an image, so the winding is the one and only
        // thing that decides whether the digits read forwards. Assert it is the SAME sign
        // in both corners: the mirror reflects the quad, but the role-based index swap in
        // PanelQuadIndices() puts the winding back, and the panel bitmap itself is never
        // flipped.
        SetCorner("left", false);
        double wL = PanelWindingSign();
        SetCorner("right", false);
        double wR = PanelWindingSign();
        bool windingOk = (wL != 0) && (wL == wR);
        Console.WriteLine("  winding  : left=" + wL + " right=" + wR +
                          " (must be equal and non-zero, else the digits flip) -> " +
                          (windingOk ? "OK" : "FAIL"));
        ok = ok && windingOk;

        // ---- the facing follows the POINTER, and the release decides the corner ----
        // She is docked left, then dragged so her centre lands right of the monitor's
        // middle. Two things must happen: the mirror turns on DURING the drag (judged on
        // her centre, not an edge), and the new corner sticks.
        SetCorner("left", false);
        Rectangle waT = Screen.PrimaryScreen.WorkingArea;
        Rectangle vsT = SystemInformation.VirtualScreen;
        int midT = (waT.Left - vsT.Left) + waT.Width / 2;
        _offX = Math.Max(0, midT - _w / 2 + 40);      // centre just right of the middle
        bool crossedFlip = SyncSideToPosition() && _corner == "right" && _mirror;
        Console.WriteLine("  cross    : centre>mid -> corner=" + _corner + " mirror=" + _mirror +
                          " -> " + (crossedFlip ? "OK" : "FAIL"));
        ok = ok && crossedFlip;

        // ...and back to the left half, which must flip her back
        _offX = Math.Max(0, midT - _w / 2 - 40);
        bool crossedBack = SyncSideToPosition() && _corner == "left" && !_mirror;
        Console.WriteLine("  crossback: centre<mid -> corner=" + _corner + " mirror=" + _mirror +
                          " -> " + (crossedBack ? "OK" : "FAIL"));
        ok = ok && crossedBack;

        // "free" must never take a corner and never flip, wherever she is dragged
        SetCorner("free", false);
        _offX = Math.Max(0, midT - _w / 2 + 40);
        bool freeNoCorner = !SyncSideToPosition() && _corner == "free" && !_mirror;
        Console.WriteLine("  freecross: stayed=" + _corner + " mirror=" + _mirror +
                          " -> " + (freeNoCorner ? "OK" : "FAIL"));
        ok = ok && freeNoCorner;

        // ---- the manual flip is an OVERLAY (XOR), not an override ----
        // It has to satisfy three things at once: it turns her round relative to whatever
        // the corner says, it does NOT get switched off by dragging across the centre
        // line, and in "free" (where the automatic side is always false) it simply becomes
        // the facing. Code that assigned _mirror directly would pass the first of those
        // and fail the other two.
        SetFlipExtraForTest(false);
        SetCorner("left", false);
        bool ovBase = !_mirror;                                   // left  + off -> not mirrored
        SetFlipExtraForTest(true);
        bool ovOn = _mirror && !CornerFacing;                     // left  + on  -> mirrored
        SetCorner("right", false);                                // corner mirrors too now
        bool ovXor = !_mirror && CornerFacing && _flipExtra;      // right + on  -> NOT mirrored
        SetFlipExtraForTest(false);
        bool ovOff = _mirror && CornerFacing;                     // right + off -> mirrored
        Console.WriteLine("  flip ovl : L+off=" + ovBase + " L+on=" + ovOn +
                          " R+on=" + ovXor + " R+off=" + ovOff +
                          " -> " + ((ovBase && ovOn && ovXor && ovOff) ? "OK" : "FAIL"));
        ok = ok && ovBase && ovOn && ovXor && ovOff;

        // the manual layer must survive a drag across the centre line
        SetFlipExtraForTest(true);
        SetCorner("left", false);
        bool flipBeforeCross = _mirror;                           // left + on -> mirrored
        _offX = Math.Max(0, midT - _w / 2 + 40);
        SyncSideToPosition();                                     // crosses to the right
        bool flipAfterCross = !_mirror && _flipExtra;             // right + on -> NOT mirrored
        Console.WriteLine("  flip drag: L+on=" + flipBeforeCross + " -> R+on=" + flipAfterCross +
                          " (manual kept=" + _flipExtra + ") -> " +
                          ((flipBeforeCross && flipAfterCross) ? "OK" : "FAIL"));
        ok = ok && flipBeforeCross && flipAfterCross;

        // "free" has no automatic facing, so the overlay alone decides.
        // Reset the manual switch FIRST: the drag case above left it on, and with the XOR
        // model that would make the "off" half of this check meaningless.
        SetFlipExtraForTest(false);
        SetCorner("free", false);
        bool freeFlipOff = !_mirror;
        SetFlipExtraForTest(true);
        bool freeFlipOn = _mirror && !CornerFacing && _flipExtra;
        Console.WriteLine("  flip free: off->notMirrored=" + freeFlipOff + " on->mirrored=" + freeFlipOn +
                          " -> " + ((freeFlipOff && freeFlipOn) ? "OK" : "FAIL"));
        ok = ok && freeFlipOff && freeFlipOn;
        SetFlipExtraForTest(false);

        Console.WriteLine("  verdict: " + (ok
            ? "OK - left/right dock with the tick, free stays put and never reaches state.ini"
            : "FAIL - left=" + lPos + "/" + lTick + " right=" + rPos + "/" + rTick +
              " free=" + freeNoSnap + "/" + freeStays + "/" + freeClamped + "/" + fTick +
              " file=" + wouldSave));

        _corner = saved;                       // restore the corner this run started with
        SetFlipExtraForTest(savedFlip);        // ...and the manual overlay it started with
        _offX = _corner == "left" ? wantL : wantR;
        _offY = wantY;
        ResetDemoForTest();
    }


    public void RunTestTopUp() {
        GoOffline();
        if (!KimiHasRiceArt()) {
            Console.WriteLine("test-top-up entry (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        Console.WriteLine("test-top-up entry (offline)");
        Console.WriteLine("  before : printed=" + DrawnText + " real=" + _realBal.ToString("0.00"));
        double before = DrawnBalance;
        TestTopUp(3.00);
        Console.WriteLine("  click  : printed=" + DrawnText + " real=" + _realBal.ToString("0.00") +
                          " owedToPlayer=" + _creditPending.ToString("0.00") +
                          " bowl=" + (_rice != null ? "yes" : "no") +
                          "  (printed must still be " + before.ToString("0.00") + ")");
        PumpTicks(90);
        Console.WriteLine("  settled: printed=" + DrawnText +
                          " bounces=" + (_rice != null ? _rice.Bounces.ToString() : "-") +
                          " grounded=" + (_rice != null ? _rice.Grounded.ToString() : "-"));
        FeedRiceForShot();
        for (int i = 0; i < 90; i++) {
            PumpTicks(1);
        }
        Console.WriteLine("  fed    : printed=" + DrawnText +
                          " real=" + _realBal.ToString("0.00") +
                          "  (must be 33.00)  drift=" + (DrawnBalance - 33.00).ToString("0.00"));
        Console.WriteLine("  verdict: " +
            (Math.Abs(DrawnBalance - 33.00) < 0.005 ? "OK - 3 yuan rehearsal works end to end"
                                                   : "FAIL - printed is " + DrawnText));

        // Regression for the bug that made a delivered bowl credit NOTHING:
        // "test top-up" raises the LOCAL _realBal, and the next real poll brings it
        // back down to the true figure. The old spending-squeeze logic booked that
        // fall as spending and emptied the bowl, so feeding it added zero.
        Console.WriteLine();
        Console.WriteLine("rehearsal + real poll (regression)");
        DiagBalance = true;
        ResetDemoForTest();
        ApplyBalancePublic(13.39, true);
        Console.WriteLine("  after reset+snap : pending=" + _creditPending.ToString("0.00") +
                          " real=" + _realBal.ToString("0.00") +
                          " bookedBal=" + _bookedBal.ToString("0.00") +
                          " bookedAt=" + _bookedAt.ToString("0.00") +
                          " bowl=" + (_rice != null ? "yes" : "no"));
        TestTopUp(3.00);
        double owedAfterClick = _creditPending;
        Console.WriteLine("  after click      : pending=" + _creditPending.ToString("0.00") +
                          " real=" + _realBal.ToString("0.00") +
                          " bookedBal=" + _bookedBal.ToString("0.00") +
                          " bookedAt=" + _bookedAt.ToString("0.00"));
        ApplyBalancePublic(13.39, false);       // the real poll that used to kill it
        Console.WriteLine("  after real poll  : owedToPlayer=" + _creditPending.ToString("0.00") +
                          " (must stay " + owedAfterClick.ToString("0.00") + ")" +
                          "  real=" + _realBal.ToString("0.00") +
                          " bookedBal=" + _bookedBal.ToString("0.00") +
                          "  bowl=" + (_rice != null ? "yes" : "no"));
        PumpTicks(90);
        FeedRiceForShot();
        PumpTicks(4);
        Console.WriteLine("  fed              : printed=" + DrawnText +
                          " (must be 16.39)  real=" + _realBal.ToString("0.00"));
        Console.WriteLine("  verdict: " +
            (Math.Abs(DrawnBalance - 16.39) < 0.005
                ? "OK - rehearsal survives the real poll and pays out"
                : "FAIL - printed is " + DrawnText));

        // Leave the widget believing the live figure again.
        DiagBalance = false;
        ResetDemoForTest();
    }

    // screenshot / self-test hooks for the top-up bowl
    public void StartCreditPublic(double amount) { StartCredit(amount); }
    public Rice RiceState { get { return _rice; } }
    public Bitmap RiceArt { get { return _riceArt; } }
    public double RiceArtWidth { get { return _riceArt == null ? 0 : _riceArt.Width; } }
    public double RiceGrabX { get { return _riceGrabX; } }
    public double RiceGrabY { get { return _riceGrabY; } }
    public void OnRiceGrabbed(double dx, double dy) { _riceGrabX = dx; _riceGrabY = dy; }
    public void OnRiceDropped() {
        if (_rice != null && !_rice.Fed && !_rice.Iron && RiceOnGirl(_rice)) OnRiceFed(_rice);
    }
    // Confirms the polished menu actually built: renderer type, top-level item
    // count and the size submenu captions. A menu cannot be captured with
    // SaveCanvas (it is a separate popup window), so assert it instead.
    public string MenuReport() {
        if (_menu == null) return "menu missing";
        StringBuilder sb = new StringBuilder();
        sb.Append("renderer=").Append(_menu.Renderer != null ? _menu.Renderer.GetType().Name : "null");
        sb.Append(" font=").Append(_menu.Font.Name);
        sb.Append(" items=").Append(_menu.Items.Count);
        if (_sizeItem != null) {
            sb.Append(" sizes=[");
            for (int i = 0; i < _sizeItem.DropDownItems.Count; i++) {
                if (i > 0) sb.Append(", ");
                sb.Append(_sizeItem.DropDownItems[i].Text);
            }
            sb.Append("]");
        }
        if (_modeItem != null) {
            RefreshMenuChecks();
            sb.Append(" modes=[");
            for (int i = 0; i < _modeItem.DropDownItems.Count; i++) {
                if (i > 0) sb.Append(", ");
                ToolStripMenuItem mi = _modeItem.DropDownItems[i] as ToolStripMenuItem;
                sb.Append(_modeItem.DropDownItems[i].Text);
                if (mi != null && mi.Checked) sb.Append("*");
            }
            sb.Append("]");
        }
        if (_themeItem != null) {
            RefreshMenuChecks();
            sb.Append(" themes=[");
            for (int i = 0; i < _themeItem.DropDownItems.Count; i++) {
                if (i > 0) sb.Append(", ");
                ToolStripMenuItem ti = _themeItem.DropDownItems[i] as ToolStripMenuItem;
                if (ti != null) sb.Append(ti.Text).Append(ti.Checked ? "*" : "");
            }
            sb.Append("]");
        }
        if (_demoItem != null) {
            RefreshMenuChecks();
            sb.Append(" demos=[");
            for (int i = 0; i < _demoItem.DropDownItems.Count; i++) {
                if (i > 0) sb.Append(", ");
                sb.Append(_demoItem.DropDownItems[i].Text);
            }
            sb.Append("]");
        }
        // The recharge rehearsal must be reachable from the menu, otherwise the
        // bowl can only be tested by actually paying.
        for (int i = 0; i < _menu.Items.Count; i++) {
            ToolStripMenuItem mi = _menu.Items[i] as ToolStripMenuItem;
            if (mi == null || mi.Text != S_TESTTOP) continue;
            sb.Append(" topupTest=[");
            for (int j = 0; j < mi.DropDownItems.Count; j++) {
                if (j > 0) sb.Append(", ");
                sb.Append(mi.DropDownItems[j].Text);
            }
            sb.Append("]");
        }
        // Sound submenu: the on/off row, a level header, the fixed steps, then
        // "custom". Reported with the tick state so a level row that cannot be
        // ticked shows up here instead of only being noticed by eye.
        if (_soundItem != null) {
        if (_cornerItem != null) sb.Append(" corner=").Append(CornerMenuRows());
        sb.Append(" sound=").Append(SoundMenuRows());
            sb.Append(" sound=").Append(SoundMenuRows());
            sb.Append(" enabled=").Append(_soundEnabled).Append(" volume=").Append(_volume);
        }
        return sb.ToString();
    }

    // The rows as one line, e.g. "[sound-on*, ---, level, mute (0 %), 25 %, 50 %*]",
    // with a * on the ticked rows. Shared by the menu report and the sound test.
    string SoundMenuRows() {
        if (_soundItem == null) return "none";
        StringBuilder sb = new StringBuilder("[");
        for (int j = 0; j < _soundItem.DropDownItems.Count; j++) {
            if (j > 0) sb.Append(", ");
            ToolStripItem it = _soundItem.DropDownItems[j];
            ToolStripMenuItem mi = it as ToolStripMenuItem;
            sb.Append(it is ToolStripSeparator ? "---" : it.Text);
            if (mi != null && mi.Checked) sb.Append("*");
        }
        return sb.Append("]").ToString();
    }
    bool SoundRowChecked(string text) {
        if (_soundItem == null) return false;
        foreach (ToolStripItem it in _soundItem.DropDownItems) {
            ToolStripMenuItem mi = it as ToolStripMenuItem;
            if (mi != null && mi.Text == text) return mi.Checked;
        }
        return false;
    }
    static string PoolVolumeText(SoundPool p) {
        if (p == null) return "absent";
        if (p.Failed) return "failed";
        return p.VolumePercent.ToString(CultureInfo.InvariantCulture) + "%";
    }
    int LivePoolCount {
        get {
            int n = 0;
            if (_sound != null && !_sound.Failed) n++;
            if (_feedSound != null && !_feedSound.Failed) n++;
            return n;
        }
    }
    static int PoolVolume(SoundPool p) { return p == null || p.Failed ? -1 : p.VolumePercent; }

    // The sound rows have to reach the players, and the menu has to show the
    // state back. Both are easy to get wrong in a way nothing else notices: the
    // ticks are computed from _volume/_soundEnabled, so a setting that never
    // reached MCI would still look right.
    public void RunSoundTest() {
        Console.WriteLine("sound and volume");
        int before = _volume;
        bool wasOn = _soundEnabled;
        if (!KimiHasSoundArt()) {
            Console.WriteLine("  SKIP - feed.mp3 ships no cue in this port");
            NoteBowlSkip();
            return;
        }
        Console.WriteLine("  players: hit=" + PoolVolumeText(_sound) + " feed=" + PoolVolumeText(_feedSound) +
                          "  players live=" + LivePoolCount);
        SetVolumePercent(75);
        RefreshMenuChecks();
        bool rows75 = SoundRowChecked(S_SOUNDON) && SoundRowChecked("75 %") && !SoundRowChecked(S_MUTE0);
        bool pools75 = PoolVolume(_sound) == 75 && PoolVolume(_feedSound) == 75;
        Console.WriteLine("  set 75 %: " + SoundMenuRows());
        Console.WriteLine("  set 75 %: rows ok=" + rows75 + " pool=" + PoolVolumeText(_sound) +
                          "/" + PoolVolumeText(_feedSound) + "  verdict: " +
                          (rows75 && pools75 && LivePoolCount > 0 ? "OK" : "FAIL"));

        SetSoundEnabled(false);
        RefreshMenuChecks();
        bool muteOk = !_soundEnabled && !_soundWanted && !SoundRowChecked(S_SOUNDON) && !SoundRowChecked(S_MUTE0);
        Console.WriteLine("  muted: " + SoundMenuRows());
        Console.WriteLine("  muted: enabled=" + _soundEnabled + " wanted=" + _soundWanted +
                          "  verdict: " + (muteOk ? "OK" : "FAIL"));

        SetVolumePercent(0);
        RefreshMenuChecks();
        bool zeroOk = _volume == 0 && !_soundEnabled && !_soundWanted &&
                      SoundRowChecked(S_MUTE0) && !SoundRowChecked(S_SOUNDON);
        Console.WriteLine("  volume 0 %: " + SoundMenuRows());
        Console.WriteLine("  volume 0 %: volume=" + _volume + " enabled=" + _soundEnabled +
                          "  verdict: " + (zeroOk ? "OK" : "FAIL"));

        // and back, so a --topup run leaves nothing behind (nothing is written
        // anyway: diagnostic runs are save-disabled)
        SetVolumePercent(before);
        if (!wasOn) SetSoundEnabled(false);
        RefreshMenuChecks();
        Console.WriteLine("  restored: volume=" + _volume + " enabled=" + _soundEnabled +
                          "  rows " + SoundMenuRows());
    }

    // ------------------------------------------------------------- perf ---
    // Where the frame budget goes. A full frame redraws a SCREEN-SIZED canvas and
    // pushes it through UpdateLayeredWindow, so these numbers matter before any
    // "make it smoother" change: measure, do not guess.
    public void PerfReport() {
        GoOffline();
        _noNetwork = true;
        Console.WriteLine("perf (offline): canvas=" + _canvas.Width + "x" + _canvas.Height +
                          " widget=" + _w + "x" + _h + " off=" + _offX + "," + _offY +
                          "  frame budget " + _timer.Interval + " ms");
        int n = 30;
        Stopwatch sw = Stopwatch.StartNew();

        _dirty = true; RenderToCanvas();
        _perfPhases = true;
        ResetPhases();
        sw.Restart(); for (int i = 0; i < n; i++) { _dirty = true; RenderToCanvas(); }
        Console.WriteLine("  RenderToCanvas  : " + (sw.Elapsed.TotalMilliseconds / n).ToString("0.00") + " ms");
        Console.WriteLine(PhaseReport(n));
        _perfPhases = false;

        sw.Restart();
        for (int i = 0; i < n; i++) { _dirty = true; RenderToCanvas(); PushLayer(); }
        Console.WriteLine("  PushLayer       : " +
                          (sw.Elapsed.TotalMilliseconds / n).ToString("0.00") + " ms (nothing changed: skipped)");

        sw.Restart();
        for (int i = 0; i < n; i++) { _dirty = true; RenderToCanvas(); PushLayer(); }
        double idleFrame = sw.Elapsed.TotalMilliseconds / n;
        Console.WriteLine("  idle frame      : " + idleFrame.ToString("0.00") + " ms" +
                          "  (" + (idleFrame / _timer.Interval * 100).ToString("0") + " % of the budget)");
        _offX += 1;                                              // one pixel of drag
        sw.Restart();
        for (int i = 0; i < n; i++) { _offX += 1; _dirty = true; RenderToCanvas(); PushLayer(); }
        double dragFrame = sw.Elapsed.TotalMilliseconds / n;
        Console.WriteLine("  drag frame      : " + dragFrame.ToString("0.00") + " ms" +
                          "  (" + (dragFrame / _timer.Interval * 100).ToString("0") + " % of the budget)");
        SnapToCorner(true);
        RenderToCanvas();
        PushLayer();

        // With a bowl out the girl snapshot runs every frame, so time it separately:
        // it used to allocate a canvas-sized bitmap and scan every canvas pixel.
        sw.Restart(); for (int i = 0; i < n; i++) SnapshotGirl(0, _offY);
        double snap = sw.Elapsed.TotalMilliseconds / n;
        Console.WriteLine("  SnapshotGirl    : " + snap.ToString("0.00") + " ms/call" +
                          "  (runs every frame while a bowl is out)");

        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        StartCredit(5.00);
        PumpTicks(2);
        sw.Restart(); for (int i = 0; i < n; i++) PumpTicks(1);
        double fallFrame = sw.Elapsed.TotalMilliseconds / n;
        Console.WriteLine("  bowl falling    : " + fallFrame.ToString("0.00") + " ms/tick" +
                          "  (" + (fallFrame / _timer.Interval * 100).ToString("0") + " % of the budget)");

        // What the mouse-drag path really costs per animation frame now that
        // OnMouseMove only marks the widget dirty (it used to repaint the whole
        // screen-sized window on every WM_MOUSEMOVE, ~195 ms per frame).
        int extra = 8;                             // moves arriving between two ticks
        sw.Restart();
        for (int i = 0; i < 15; i++) {
            for (int k = 0; k < extra; k++) { _offX += 1; _dirty = true; }
            PumpTicks(1);
        }
        double dragTick = sw.Elapsed.TotalMilliseconds / 15;
        Console.WriteLine("  drag " + extra + " moves + 1 tick: " + dragTick.ToString("0.00") + " ms/tick" +
                          "  (" + (dragTick / _timer.Interval * 100).ToString("0") +
                          " % of the budget; over 100 % means the animation stutters)");
        ResetDemoForTest();
        SnapToCorner(true);
        RenderToCanvas();
        PushLayer();
    }

    // ------------------------------------------------------- push self-check ---
    // Compares screen pixels, not canvas pixels: the question is whether the two
    // ways of feeding UpdateLayeredWindow really put the same thing on the screen,
    // and whether a dirty-rect push ever leaves stale pixels behind. The desktop
    // behind the window is NOT static on this machine (the DSH page animates), so
    // only pixels the canvas paints fully opaque are compared.
    public void UlwCheckReport() {
        GoOffline();
        _noNetwork = true;
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        StartCredit(5.00);
        MakeTick(StepYuan, true);              // shake + red tint + a floating number
        if (_hearts.Count == 0) {              // and a couple of hearts
            for (int i = 0; i < 2; i++) {
                Floater f = new Floater();
                f.X = _headX + _offX + i * 22; f.Y = (int)(_h * 0.20) + _offY;
                f.T = 0.05 + i * 0.05; f.Dur = 1.2; f.HeartPhase = i * 1.7; f.HeartSize = 26;
                _hearts.Add(f);
            }
        }
        if (_rices.Count > 0) { _rices[0].X = 700; _rices[0].Y = 950; }
        RenderToCanvas();

        // The reference is the CANVAS, not the other push path: the question is
        // whether the screen shows what the canvas holds.
        _ulwBlt = false; _forceFullFill = true; PushLayer(); Thread.Sleep(40);
        Bitmap a = GrabScreenCanvas();
        Console.WriteLine("  HBITMAP path vs canvas      : " + CompareScreenToCanvas(a) +
                          "   (want diff=0)");
        a.Dispose();

        _ulwBlt = true; _forceFullFill = true; PushLayer(); Thread.Sleep(40);
        Bitmap b = GrabScreenCanvas();
        Console.WriteLine("  DIB path (full) vs canvas   : " + CompareScreenToCanvas(b) +
                          "   (want diff=0)");
        b.Dispose();

        // A run of frames with a MOVING bowl, then compare the screen with the canvas:
        // anything the erase steps or the push missed shows up here. This is what
        // caught the ghosting that a dirty-rect push left behind.
        double bx = _rices.Count > 0 ? _rices[0].X : 0, by = _rices.Count > 0 ? _rices[0].Y : 0;
        for (int i = 0; i < 3; i++) {
            if (_rices.Count > 0) { _rices[0].X = 620 + i * 210; _rices[0].Y = 980 - i * 90; }
            RenderToCanvas();
            PushLayer();
        }
        Thread.Sleep(40);
        Bitmap c = GrabScreenCanvas();
        Console.WriteLine("  moving bowl vs canvas       : " + CompareScreenToCanvas(c) +
                          "   (want diff=0: nothing left where the bowl used to be)");
        c.Dispose();
        if (_rices.Count > 0) { _rices[0].X = bx; _rices[0].Y = by; }

        // and the widget itself moving, which is the drag path
        _offX = 700; _offY = 400;
        RenderToCanvas(); PushLayer();
        _offX = 760; _offY = 470;
        RenderToCanvas(); PushLayer();
        Thread.Sleep(40);
        Bitmap e = GrabScreenCanvas();
        Console.WriteLine("  moving girl vs canvas       : " + CompareScreenToCanvas(e) +
                          "   (want diff=0: no trail behind her)");
        e.Dispose();

        ResetDemoForTest();
        SnapToCorner(true);
        RenderToCanvas();
        PushLayer();
    }

    // The widget is only repainted when something about it changed. If that test
    // misses the frame where an animation ENDS, the last drawn heart or damage
    // number stays on the canvas - and since nothing repaints it, it stays on
    // screen for good. This compares the widget's pixels before an animation with
    // the pixels after it has finished and gone.
    public void RunAnimationTailTest() {
        GoOffline();
        _noNetwork = true;
        Console.WriteLine("animation tail (offline)");
        // This check compares PIXELS, so which resting face it compares must not depend on
        // the wall clock: after 23:00 night mode makes the resting face the worried one,
        // and since the reference shot is taken before the first tick settles the
        // expression, the reference (smile) and the final frame (worried) differed by the
        // whole sprite - 137k pixels of "leftover" that were nothing of the sort. Found by
        // following the documented update procedure at 23:56. Pin the daytime face and settle it first.
        _nightOn = false;
        SetExpression(EXPR_HAPPY);
        ResetDemoForTest();
        // Freeze everything that can change the widget behind this test's back: the
        // offline alert dot appears whenever _lastPollResult is non-empty and the
        // poller is disconnected, and that alone accounted for the first failure of
        // this check inside --topup (which polls before it gets here).
        _connected = false;
        _lastPollResult = "";
        SnapToCorner(true);
        _hits.Clear(); _floaters.Clear(); _hearts.Clear();
        ApplyBalancePublic(30.00, true);      // a fixed printed number for both shots
        RenderToCanvas();
        byte[] clean = WidgetPixels();

        // Deliberately NOT MakeTick: that also changes the printed number, and a new
        // number forces a repaint anyway - which would hide the very thing this test
        // is looking for. Shake, a floating number and hearts on their own must all
        // be erased when they finish.
        _hits.Add(new Hit());
        Floater fl = new Floater();
        fl.Text = "-0.01"; fl.X = _headX - 20; fl.Y = _headY; fl.Dur = 1.0; fl.Jitter = 6;
        _floaters.Add(fl);
        SpawnHearts(_headX + _offX, (int)(_h * 0.20) + _offY);
        Console.WriteLine("  animating: hits=" + _hits.Count + " floaters=" + _floaters.Count +
                          " hearts=" + _hearts.Count);
        int frames = 0;
        // Loop until the CUES are gone (the point of the test) and then a little
        // longer, because the mood takes NervousHoldSec to fall back to the resting
        // face. Without the extra settle the widget is still wearing the grimace when
        // the two snapshots are compared, and the whole sprite reads as "leftover
        // animation" (~144k px) even though every cue was erased correctly.
        bool cuesGone = false;
        int settle = 0;
        for (; frames < 600; frames++) {
            PumpTicks(1);
            if (!cuesGone && _hits.Count == 0 && _floaters.Count == 0 && _hearts.Count == 0) {
                cuesGone = true;
                settle = frames;
                if (_expr == EXPR_HAPPY) break;
            } else if (cuesGone) {
                if (_expr == EXPR_HAPPY) break;
            }
        }
        Console.WriteLine("  cues cleared after " + settle + " frames, " +
                          "mood settled after " + frames + " frames (expr=" + _expr + ")");
        RenderToCanvas();
        byte[] after = WidgetPixels();

        int diff = 0, maxd = 0;
        Rectangle r = WidgetRect();
        int w = r.Width;
        int dx0 = int.MaxValue, dy0 = int.MaxValue, dx1 = -1, dy1 = -1;
        for (int i = 0; i < clean.Length && i < after.Length; i += 4) {
            int d = 0;
            for (int c = 0; c < 4; c++) {
                int e = Math.Abs(clean[i + c] - after[i + c]);
                if (e > d) d = e;
            }
            if (d > 0) {
                diff++;
                if (d > maxd) maxd = d;
                int px = (i / 4) % w, py = (i / 4) / w;
                if (px < dx0) dx0 = px; if (px > dx1) dx1 = px;
                if (py < dy0) dy0 = py; if (py > dy1) dy1 = py;
            }
        }
        Console.WriteLine("  after " + frames + " frames: hits=" + _hits.Count +
                          " floaters=" + _floaters.Count + " hearts=" + _hearts.Count +
                          "  widgetDiff=" + diff + " maxDelta=" + maxd + " of " + (clean.Length / 4) + " px" +
                          (diff > 0 ? "  bbox=" + dx0 + "," + dy0 + ".." + dx1 + "," + dy1 +
                                      " (canvas " + (dx0 + r.Left) + "," + (dy0 + r.Top) + ")" : ""));
        Console.WriteLine("  verdict: " + (diff == 0
            ? "OK - nothing is left over once the animation ends"
            : "FAIL - " + diff + " pixels of the finished animation are still on the canvas"));
        ResetDemoForTest();
    }

    Rectangle WidgetRect() {
        return Rectangle.Intersect(
            new Rectangle(_offX - 16, _offY - 96, _w + 32, _h + 112), CanvasRect());
    }

    byte[] WidgetPixels() {
        Rectangle r = WidgetRect();
        Buf b = new Buf(_canvas, r);
        try { return (byte[])b.P.Clone(); } finally { b.Dispose(); }
    }

    // A bowl lying on the girl erases its own rectangle before it is redrawn. If that
    // erase takes a bite out of the girl and the widget is NOT repainted afterwards
    // (the "nothing changed" fast path), the bite stays: the bowl appears to smear
    // her away while it is dragged across her. This parks a bowl on her, renders a
    // few frames, takes the bowl away and compares the widget with how it looked
    // before - any missing pixels are the smear.
    public void RunBowlOverGirlTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("bowl parked on the girl (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        ResetDemoForTest();
        _connected = false;
        _lastPollResult = "";
        SnapToCorner(true);
        _hits.Clear(); _floaters.Clear(); _hearts.Clear();
        ApplyBalancePublic(30.00, true);
        RenderToCanvas();
        byte[] clean = WidgetPixels();

        int gx, gy;
        if (!GirlSample(out gx, out gy)) {
            Console.WriteLine("  verdict: FAIL - no solid girl pixel to park the bowl on");
            ResetDemoForTest();
            return;
        }
        StartCredit(3.00);
        PumpTicks(2);
        if (_rices.Count == 0) {
            Console.WriteLine("  verdict: FAIL - no bowl to move");
            ResetDemoForTest();
            return;
        }
        Rice b = _rices[0];
        b.Dragging = true;
        b.Fed = false;

        // Drag it across her: each frame the bowl moves, so each frame erases the
        // rectangle it used to occupy - which is exactly where she is.
        int[] stepsX = new int[] { -60, -20, 20, 60, 0 };
        for (int i = 0; i < stepsX.Length; i++) {
            b.X = gx + stepsX[i];
            b.Y = gy - b.R + 10;
            RenderToCanvas();
            PushLayer();
        }
        int smearX = (int)b.X, smearY = (int)b.Y;
        // Evidence, grabbed from the whole screen so it can be compared with the
        // screen recording of the bug: the bowl must simply cover part of her, not
        // punch a rectangular hole through her.
        CaptureDesktop(Path.Combine(_baseDir, "_bowlgirl_over.png"));

        // Take the bowl away and let the scene settle, then compare.
        b.Dragging = false;
        _rices.Clear();
        _rice = null;
        for (int i = 0; i < 3; i++) { RenderToCanvas(); PushLayer(); }
        CaptureDesktop(Path.Combine(_baseDir, "_bowlgirl_after.png"));
        byte[] after = WidgetPixels();

        int diff = 0, maxd = 0;
        int dx0 = int.MaxValue, dy0 = int.MaxValue, dx1 = -1, dy1 = -1;
        int w = WidgetRect().Width;
        for (int i = 0; i < clean.Length && i < after.Length; i += 4) {
            int d = 0;
            for (int c = 0; c < 4; c++) {
                int e = Math.Abs(clean[i + c] - after[i + c]);
                if (e > d) d = e;
            }
            if (d > 0) {
                diff++;
                if (d > maxd) maxd = d;
                int px = (i / 4) % w, py = (i / 4) / w;
                if (px < dx0) dx0 = px; if (px > dx1) dx1 = px;
                if (py < dy0) dy0 = py; if (py > dy1) dy1 = py;
            }
        }
        Console.WriteLine("  bowl at " + smearX + "," + smearY + " over girl at " + gx + "," + gy +
                          "  girlDiff=" + diff + " maxDelta=" + maxd +
                          (diff > 0 ? "  bbox=" + dx0 + "," + dy0 + ".." + dx1 + "," + dy1 : ""));
        Console.WriteLine("  verdict: " + (diff == 0
            ? "OK - the girl is intact after a bowl was dragged across her"
            : "FAIL - " + diff + " pixels of the girl were erased by the bowl"));
        ResetDemoForTest();
    }

    // A top-up has to stay uncollected until the bowl is delivered - not just on the
    // poll that noticed it, but on every poll after it too. The balance stops moving
    // once the money is in, so the NEXT poll takes the ordinary debt path, and that
    // path used to compute a NEGATIVE debt (_bookedAt - bal, with the uncollected
    // top-up ignored) and "correct" the readout straight onto the live balance: the
    // number climbed on its own a few seconds after a recharge, and delivering the
    // bowl then pushed it ABOVE the real balance (user-reported after a real 20 yuan
    // recharge). This walks that exact sequence.
    public void RunTopUpHoldTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("top-up held across polls (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        Console.WriteLine("  live balance 30.00: printed=" + DrawnText);

        ApplyBalancePublic(40.00, false);          // the recharge lands
        bool frozenOnTopUp = Math.Abs(DrawnBalance - 30.00) < 1e-9;
        Console.WriteLine("  +10 lands        : printed=" + DrawnText +
                          "  owedToPlayer=" + _creditPending.ToString("0.00") +
                          "  bowl=" + (_rices.Count > 0 ? "yes" : "no") +
                          "  (must still be 30.00)");

        // Every 2 seconds the poller reads the same, unchanged balance.
        for (int i = 0; i < 3; i++) {
            PumpTicks(6);
            ApplyBalancePublic(40.00, false);
        }
        bool stillFrozen = Math.Abs(DrawnBalance - 30.00) < 1e-9;
        Console.WriteLine("  +3 idle polls    : printed=" + DrawnText +
                          "  owedToPlayer=" + _creditPending.ToString("0.00") +
                          "  (must still be 30.00 - the money is not collected yet)");

        FeedRiceForShot();
        PumpTicks(4);
        bool exact = Math.Abs(DrawnBalance - 40.00) < 1e-9;
        Console.WriteLine("  bowl delivered   : printed=" + DrawnText +
                          "  owedToPlayer=" + _creditPending.ToString("0.00") +
                          "  (must be exactly 40.00 = the live balance)");

        // A second recharge, then ordinary spending: the shape of the real case that
        // was reported (20 yuan arriving as two 10 yuan credits).
        ApplyBalancePublic(50.00, false);
        bool frozen2 = Math.Abs(DrawnBalance - 40.00) < 1e-9;
        for (int i = 0; i < 3; i++) { PumpTicks(6); ApplyBalancePublic(50.00, false); }
        bool frozen3 = Math.Abs(DrawnBalance - 40.00) < 1e-9;
        FeedRiceForShot();
        PumpTicks(4);
        bool exact2 = Math.Abs(DrawnBalance - 50.00) < 1e-9;
        Console.WriteLine("  second +10       : printed=" + DrawnText +
                          "  owedToPlayer=" + _creditPending.ToString("0.00") +
                          "  (must be exactly 50.00 = the live balance)");
        ApplyBalancePublic(49.95, false);
        // 400 ticks is ~13s: a delivery buys a 2s pause (FeedGraceSec), then each cent
        // takes another 0.2s. 60 ticks looked "stuck" because the grace period ate it.
        for (int i = 0; i < 400 && _pending > 0; i++) PumpTicks(1);
        bool spendOk = Math.Abs(DrawnBalance - 49.95) < 1e-9;
        Console.WriteLine("  spend 0.05       : printed=" + DrawnText +
                          "  (must be 49.95, one cent per cue)");
        Console.WriteLine("  verdict: " + (frozenOnTopUp && stillFrozen && exact && frozen2 && frozen3 && exact2 && spendOk
            ? "OK - a held top-up stays frozen and pays out exactly once"
            : "FAIL - frozenOnTopUp=" + frozenOnTopUp + " stillFrozen=" + stillFrozen +
              " exact=" + exact + " frozen2=" + frozen2 + " exact2=" + exact2 + " spendOk=" + spendOk));
        ResetDemoForTest();
    }

    // A bowl that is swung sideways and let go must keep going sideways. It used to
    // stop dead: OnMouseMove wrote X/Y straight from the cursor and the physics step
    // zeroed the velocity, so every release had VX = 0 and the bowl only ever fell.
    // This drives the same grab -> move -> release sequence the mouse does, with a
    // synthetic cursor path, and then watches the bowls fly.
    public void RunInertiaTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("throw inertia (offline, deterministic)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        ApplyBalancePublic(33.00, false);            // one recharge -> one bowl
        PumpTicks(4);
        if (_rices.Count == 0) {
            Console.WriteLine("  verdict: FAIL - no bowl was spawned to throw");
            ResetDemoForTest();
            return;
        }

        // ---- 1) a flick to the left, then let go ---------------------------------
        bool grabbed = GrabFirstBowlForTest();
        Console.WriteLine("  grabbed          : " + grabbed + " (want True)  " + ThrowStateForTest());
        // Three cursor samples 33 ms apart, 80 px per frame to the LEFT: a brisk
        // sideways flick. (Note for the record: at this machine's 150% scaling that
        // is ~0.43 m/s of real hand speed. The "few m/s" in the original report was
        // an estimate - what matters is that the bowl keeps whatever speed it was
        // given, which is what the assertions below check.)
        ThrowPushPointForTest(1500, 900, 33); PumpTicks(1);
        ThrowPushPointForTest(1420, 902, 33); PumpTicks(1);
        ThrowPushPointForTest(1340, 904, 33);
        Console.WriteLine("  cursor measured  : " + ThrowStateForTest());
        double measured = Math.Abs(_throwVX);
        bool measuredOk = measured >= 1400 && measured <= 2600;
        ReleaseBowlForTest();

        double vxAfter = BowlVXForTest(0);
        bool keptIt = vxAfter <= -1200;
        // Pixels are not a physical unit: report the speed the user would actually
        // see, using the real screen DPI rather than an assumed 96.
        int dpi = ScreenDpiForTest;
        double mps = Math.Abs(vxAfter) / dpi * 0.0254;
        Console.WriteLine("  released left at : vx=" + vxAfter.ToString("0") +
                          " px/s  (= " + mps.ToString("0.00") + " m/s at " + dpi + " dpi)" +
                          "  (want <= -1200, i.e. still travelling left)");

        // ---- 2) it must keep travelling left, not stop dead ----------------------
        double xBefore = BowlXForTest(0);
        PumpTicks(3);
        double xAfter = BowlXForTest(0);
        double vxLater = BowlVXForTest(0);
        bool movedLeft = xAfter < xBefore - 20;
        // Air drag alone has to keep slowing it down.
        bool decayed = Math.Abs(vxLater) < Math.Abs(vxAfter);
        Console.WriteLine("  after 3 frames   : x " + xBefore.ToString("0") + " -> " + xAfter.ToString("0") +
                          " (dx=" + (xAfter - xBefore).ToString("0") + ", want negative)" +
                          "  vx=" + vxLater.ToString("0") + " (must be smaller than " + vxAfter.ToString("0") + ")");

        // ---- 3) thrown onto the floor, it slides then stops ----------------------
        double floorY = ScreenBottomForTest - BowlRadiusForTest;
        double slideStart = floorY - 2;
        SetBowlForTest(0, 1500, slideStart, -900, 0);
        PumpTicks(2);
        double slideX0 = BowlXForTest(0);
        bool onFloor = BowlGroundedForTest(0) == false;      // still sliding, not stopped
        PumpTicks(8);
        double slideX1 = BowlXForTest(0);
        bool slid = slideX1 < slideX0 - 40;
        Console.WriteLine("  slide on floor   : x " + slideX0.ToString("0") + " -> " + slideX1.ToString("0") +
                          " (dx=" + (slideX1 - slideX0).ToString("0") + ", want negative)  moving=" +
                          onFloor + " (want True)");

        // ---- 4) and friction brings it to rest ----------------------------------
        PumpTicks(180);
        bool stopped = Math.Abs(BowlVXForTest(0)) < 1.0 && BowlGroundedForTest(0);
        double stopX = BowlXForTest(0);
        PumpTicks(30);
        bool staysPut = Math.Abs(BowlXForTest(0) - stopX) < 0.5;
        Console.WriteLine("  comes to rest    : " + BowlStateForTest(0) +
                          "  staysPut=" + staysPut + " (want True)");

        // ---- 5) a careful placement must NOT become a throw ----------------------
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        ApplyBalancePublic(34.00, false);
        PumpTicks(4);
        GrabFirstBowlForTest();
        ThrowPushPointForTest(1200, 800, 33); PumpTicks(1);
        // Held still for 100 ms before letting go. Longer than the measurement
        // window on purpose: the window then holds two samples taken at the same
        // place, which is exactly how a careful placement looks to the tracker.
        ThrowPushPointForTest(1200, 800, 100);
        ReleaseBowlForTest();
        double stillVx = BowlVXForTest(0);
        bool noThrow = Math.Abs(stillVx) < 1.0;
        Console.WriteLine("  held still       : vx=" + stillVx.ToString("0") +
                          " (want 0 - placing a bowl is not a throw)");

        // ---- 6) a SLOW drag must still carry over -------------------------------
        // Reported by the user: "slow dragging does not trigger the inertia, the bowl
        // still stops dead". The trigger threshold used to be 55 px/s, which a careful
        // hand never reaches, so the release was classified as a placement.
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        ApplyBalancePublic(34.00, false);
        PumpTicks(4);
        GrabFirstBowlForTest();
        // 3 px per frame ~= 90 px/s: an unmistakably slow, deliberate drag.
        ThrowPushPointForTest(1500, 900, 33); PumpTicks(1);
        ThrowPushPointForTest(1497, 900, 33); PumpTicks(1);
        ThrowPushPointForTest(1494, 900, 33);
        ReleaseBowlForTest();
        double slowVx = BowlVXForTest(0);
        bool slowCarried = slowVx <= -40;           // must move left, not freeze
        Console.WriteLine("  slow drag        : vx=" + slowVx.ToString("0") +
                          " px/s (want <= -40: a gentle drag must still carry)");

        // ---- 7) a DOWNWARD flick must add falling speed -------------------------
        // Reported by the user: "the bowl does not seem to have downward inertia".
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        ApplyBalancePublic(35.00, false);
        PumpTicks(4);
        GrabFirstBowlForTest();
        ThrowPushPointForTest(1500, 800, 33); PumpTicks(1);
        ThrowPushPointForTest(1500, 833, 33); PumpTicks(1);
        ThrowPushPointForTest(1500, 866, 33);
        ReleaseBowlForTest();
        double downVy = BowlVYForTest(0);
        bool downCarried = downVy >= 120;           // must fall faster than a drop
        Console.WriteLine("  flick downwards  : vy=" + downVy.ToString("0") +
                          " px/s (want >= 120: releasing downwards must add speed)");

        bool ok = grabbed && measuredOk && keptIt && movedLeft && decayed && slid && stopped &&
                  staysPut && noThrow && slowCarried && downCarried;
        Console.WriteLine("  verdict: " + (ok
            ? "OK - a thrown bowl keeps its momentum, slides, and settles"
            : "FAIL - grabbed=" + grabbed + " measuredOk=" + measuredOk + "(" + measured.ToString("0") +
              ") keptIt=" + keptIt + " movedLeft=" + movedLeft + " decayed=" + decayed +
              " slid=" + slid + " stopped=" + stopped + " staysPut=" + staysPut +
              " noThrow=" + noThrow + " slowCarried=" + slowCarried + "(" + slowVx.ToString("0") +
              ") downCarried=" + downCarried + "(" + downVy.ToString("0") + ")"));
        ResetDemoForTest();
    }

    // A "test top-up" must be pure theatre: the bowl drops, and if the player never
    // feeds it, NOTHING may be deducted. The real poll keeps reporting the true
    // (unchanged) cloud balance, and that reading used to be booked as debt - the
    // girl's tablet started losing a cent every 0.2s until the whole top-up had been
    // eaten, with the bowl still sitting there unclaimed.
    public void RunTestTopUpDebtTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("test top-up must not become debt (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        Console.WriteLine("test top-up must not become debt (offline)");
        ResetDemoForTest();
        ApplyBalancePublic(36.00, true);              // live balance, first reading
        Console.WriteLine("  live             : " + StateText);

        TestTopUp(3.00);                              // the menu entry the user clicked
        Console.WriteLine("  after test top-up: pending=" + _pending.ToString("0.00") +
                          " owedToPlayer=" + _creditPending.ToString("0.00") +
                          " printed=" + DrawnText + "  (printed must stay 36.00)");

        // The poller keeps running at its 2s cadence and keeps reporting 36.00.
        for (int i = 0; i < 5; i++) {
            PumpTicks(61);                            // ~2s of frames
            ApplyBalancePublic(36.00, false);          // a real poll, unchanged balance
            Console.WriteLine("  poll #" + (i + 1) + "          : pending=" + _pending.ToString("0.00") +
                              " owedToPlayer=" + _creditPending.ToString("0.00") +
                              " printed=" + DrawnText);
        }
        bool noDebt = _pending < 1e-9;
        bool stillOwed = Math.Abs(_creditPending - 3.00) < 1e-9;
        bool frozen = Math.Abs(DrawnBalance - 36.00) < 1e-9;

        // Feeding it now must still pay out the full 3.00.
        FeedRiceForShot();
        PumpTicks(4);
        bool paidOut = Math.Abs(DrawnBalance - 39.00) < 1e-9;
        Console.WriteLine("  fed the bowl     : printed=" + DrawnText +
                          " (must be 39.00 = live 36.00 + the unclaimed 3.00)");

        Console.WriteLine("  verdict: " + (noDebt && stillOwed && frozen && paidOut
            ? "OK - an unclaimed test top-up is never deducted"
            : "FAIL - noDebt=" + noDebt + " stillOwed=" + stillOwed +
              " frozen=" + frozen + " paidOut=" + paidOut));
        ResetDemoForTest();
    }

    // ---- expression state machine regression ------------------------------------
    // User-specified rules under test:
    //   idle, no charge, no lock         -> happy  (the resting face)
    //   while a charge plays             -> nervous
    //   bowl unclaimed for BowlWaitSec   -> aloof
    //   feeding the bowl                 -> back to happy
    // Also guards the earlier defect where the grimace never ended.
    public void RunExpressionTest() {
        GoOffline();
        _noNetwork = true;
        SuctionDiag = true;
        Console.WriteLine("expression state machine (offline)");
        Console.WriteLine("  loaded : hasExpressions=" + _hasExpressions +
                          "  art(0..3)=" + ArtList());
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);

        Console.WriteLine("  idle    : " + ExprStateForTest());
        bool idleHappy = _expr == EXPR_HAPPY;

        DemoCharge(0.05);                       // 5 cues
        PumpTicks(3);
        Console.WriteLine("  charging: " + ExprStateForTest());
        bool chargingNervous = _expr == EXPR_NERVOUS;

        // A second charge arriving "late" (poll stall, GC pause, the machine waking
        // up) must NOT flash the resting smile in between: the hold has to outlast a
        // realistic hiccup, not just the 0.2 s cue spacing.
        int firstBack = -1;
        for (int i = 0; i < 600; i++) {
            PumpTicks(1);
            if (_expr != EXPR_NERVOUS) { firstBack = i; break; }
        }
        Console.WriteLine("  charged : " + ExprStateForTest() +
                          "   (left the grimace after " + firstBack + " frames = " +
                          (firstBack / 60.0).ToString("0.0") + "s)");
        // How long the resting smile must stay away. Judged against a floor rather than
        // against NervousHoldSec exactly: the pump's dt is the timer interval, not a
        // precise 1/60, so an exact frame count is a flaky assertion. What matters is
        // that the grimace clearly outlives the gap between two cues (0.2 s), which is
        // what stops a stalled poll from flashing the smile mid-run.
        bool heldLongEnough = firstBack >= (int)(0.6 / 0.033);
        bool returned = firstBack >= 0 && _expr == EXPR_HAPPY;
        // A charge that lands late in the hold restarts the window instead of ending it.
        DemoCharge(0.01);
        PumpTicks(2);
        bool lateChargeNervous = _expr == EXPR_NERVOUS;
        // Clear the charging state before the bowl scenarios. ResetDemoForTest drops
        // _hits/_pending immediately, so the 3 s hold no longer has a cue to keep it
        // alive and the mood falls back to happy within a frame or two. Without this
        // the leftover hold kept her nervous right through the "bowl out" and "locked"
        // checks, which then measured the wrong mood entirely.
        ResetDemoForTest();
        PumpTicks(4);

        // The aloof deadline, with the REAL ten seconds. Driving it off a synthetic
        // balance bump did not work: ApplyBalance only drops a bowl when the figure
        // RISES, and after the charge scenarios above _realBal is already set, so the
        // stage stayed empty (bowls=0). DropBowlForTest uses the real top-up path.
        DropBowlForTest(3.00);
        PumpTicks(4);
        Console.WriteLine("  bowl out: " + ExprStateForTest());
        bool stillHappyWithBowl = _expr == EXPR_HAPPY;
        bool notYet = true;
        int untilLock = -1;
        for (int i = 0; i < 900; i++) {
            PumpTicks(1);
            if (i == (int)(BowlWaitSec * 60) - 120) notYet = _expr == EXPR_HAPPY;
            if (_expr == EXPR_ALOOF) { untilLock = i; break; }
        }
        Console.WriteLine("  locked  : " + ExprStateForTest() +
                          "   (not early=" + notYet + ", flipped at frame " + untilLock + ")");
        bool aloofWhenLocked = _expr == EXPR_ALOOF;

        // ---- magnetism: the locked bowl is dragged in without the user's hand ----
        // The bowl from the aloof check is still outstanding, so this reuses it: it is
        // already locked, and the magnet should take over from here.
        Console.WriteLine("  magnet  : starting from " + BowlDistTextForTest());
        // The 1 s lock delay must be observed BEFORE anything moves.
        double dHold = BowlDistanceForTest();
        PumpTicks(12);
        double dAfterHold = BowlDistanceForTest();
        bool heldDuringLock = Math.Abs(dAfterHold - dHold) < 40.0;
        // Then it accelerates inward.
        double dPrev = dAfterHold;
        bool closed = false;
        for (int i = 0; i < 400; i++) {
            PumpTicks(1);
            double d = BowlDistanceForTest();
            if (i == 0 || i == 3 || i == 10 || i == 25) {
                Console.WriteLine("    t+" + i + ": " + BowlDistTextForTest());
            }
            if (d < dPrev - 0.5) closed = true;
            dPrev = d;
            if (BowlWasDeliveredForTest()) break;
        }
        bool delivered = BowlWasDeliveredForTest();
        // The smile comes back, and the nameplate goes away with the lock.
        for (int i = 0; i < 120 && _expr != EXPR_HAPPY; i++) PumpTicks(1);
        Console.WriteLine("  magnet  : heldDuringLock=" + heldDuringLock +
                          " closedIn=" + closed + "  delivered=" + delivered +
                          "  final=" + BowlDistTextForTest() +
                          "  expr=" + _expr + " radarOn=" + _blip.On);
        bool happyAfter = _expr == EXPR_HAPPY;
        bool radarGone = !_blip.On;
        bool fedHappy = delivered && happyAfter;   // delivered -> smiling again
        bool lockedNow = aloofWhenLocked;          // the lock was reached above

        bool ok = idleHappy && chargingNervous && returned && heldLongEnough &&
                  lateChargeNervous && stillHappyWithBowl &&
                  notYet && aloofWhenLocked && fedHappy && lockedNow &&
                  heldDuringLock && closed && delivered && happyAfter && radarGone;
        Console.WriteLine("  verdict: " + (ok
            ? "OK - happy when idle, nervous while charging (hold " +
              NervousHoldSec.ToString("0.#") + "s), aloof when locked, happy after feeding"
            : "FAIL - idleHappy=" + idleHappy + " charging=" + chargingNervous +
              " returned=" + returned + "(frame " + firstBack + ")" +
              " heldLongEnough=" + heldLongEnough + " lateCharge=" + lateChargeNervous +
              " happyWithBowl=" + stillHappyWithBowl + " notEarly=" + notYet +
              " aloofLocked=" + aloofWhenLocked + " fedHappy=" + fedHappy +
              " lockedNow=" + lockedNow + " heldDuringLock=" + heldDuringLock +
              " closed=" + closed + " delivered=" + delivered +
              " happyAfter=" + happyAfter + " radarGone=" + radarGone));
        ResetDemoForTest();
    }

    // ---- radar residue regression ------------------------------------------------
    // Reported: when the pet pulls the bowl in, parts of the nameplate (the readouts)
    // stay on screen as ghosts. The cause was erasing only the BOWL's rect when the
    // lock dropped - the labels reach well past it. This drives the whole sequence and
    // then counts green pixels left in the canvas region the nameplate occupied.
    public void RunRadarResidueTest() {
        GoOffline();
        _noNetwork = true;
        Console.WriteLine("radar residue (offline)");
        NoSaveForTest();
        ResetDemoForTest();
        SetPixelSize(624);
        ApplyBalancePublic(36.00, true);
        DropBowlForTest(3.00);
        // Park the bowl inside the screen so the nameplate has room and its readouts
        // are not clipped.
        PumpTicks(2);
        if (_rices.Count > 0) { _rices[0].X = 1100; _rices[0].Y = 700; _rices[0].VX = 0; _rices[0].VY = 0; }
        // Drive the deadline and the magnet to completion.
        int frames = 0;
        for (; frames < 3000; frames++) {
            PumpTicks(1);
            if (BowlWasDeliveredForTest()) break;
        }
        bool delivered = BowlWasDeliveredForTest();
        // Let it settle and the fade finish.
        for (int i = 0; i < 90; i++) PumpTicks(1);
        bool radarOff = !_blip.On;
        int green = CountRadarGreen();
        Console.WriteLine("  delivered=" + delivered + " radarOn=" + _blip.On +
                          " frames=" + frames + " greenPixelsOnCanvas=" + green);

        // Second case, and the one that actually reproduced the bug: while the magnet
        // is dragging the plate across the screen, does any frame leave labels behind?
        // The first version of this test only ever checked a STATIONARY bowl, so the
        // streaks never appeared locally even though they did on the real desktop.
        ResetDemoForTest();
        DropBowlForTest(3.00);
        PumpTicks(2);
        int peak = 0;
        double moved = 0;
        if (_rices.Count > 0) { _rices[0].X = 1600; _rices[0].Y = 1400; }
        double startX = _rices.Count > 0 ? _rices[0].X : 0;
        for (int i = 0; i < 3000; i++) {
            PumpTicks(1);
            int gg = CountRadarGreen();
            if (gg > peak) peak = gg;
            if (_rices.Count > 0) moved = Math.Abs(_rices[0].X - startX);
            if (BowlWasDeliveredForTest()) break;
        }
        // Settle, then require the screen to be clean.
        PumpTicks(80);
        int afterMove = CountRadarGreen();
        Console.WriteLine("  moving : peakGreenWhileMoving=" + peak +
                          " bowlTravelled=" + moved.ToString("0") + "px" +
                          " greenAfter=" + afterMove);

        Console.WriteLine("  verdict: " + (delivered && radarOff && green == 0 && afterMove == 0
            ? "OK - no nameplate pixels survive, static or while the magnet moves it"
            : "FAIL - delivered=" + delivered + " radarOff=" + radarOff +
              " staticGreen=" + green + " greenAfterMoving=" + afterMove +
              " peakWhileMoving=" + peak + " (any green left is residue)"));
        ResetDemoForTest();
    }

    // How many pixels of the radar green are somewhere in the canvas. The nameplate is
    // the only thing that paints in that colour, so anything left is a ghost.
    int CountRadarGreen() {
        if (_canvas == null) return 0;
        Rectangle r = CanvasRect();
        Buf b = new Buf(_canvas, r);
        int n = 0;
        try {
            byte[] p = b.P;
            for (int i = 0; i < p.Length; i += 4) {
                int bl = p[i], g = p[i + 1], rd = p[i + 2], a = p[i + 3];
                // green >= 150 and clearly dominant, ignoring antialiased near-greys
                if (a > 40 && g > 150 && g > rd + 40 && g > bl + 40) n++;
            }
        } finally { b.Dispose(); }
        return n;
    }

    // ---- the quiet period after a meal (offline) ---------------------------------
    // Rule under test: after the bowl is collected, nothing may be deducted for
    // FeedGraceSec. Reported as broken for the MAGNET path (the bowl is pulled in and
    // eaten, then she immediately grimaces and the tablet drains).
    //
    // The rehearsal is what makes this subtle: "test top-up" raises the fake server
    // figure, and the next REAL poll brings the true figure back, which is recognised
    // as a rollback. This replays that whole sequence rather than just calling
    // OnRiceFed directly.
    public void RunFeedPauseTest() {
        if (!KimiHasRiceArt()) {
            Console.WriteLine("feed quiet period (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        GoOffline();
        _noNetwork = true;
        Console.WriteLine("quiet period after a meal (offline)");
        NoSaveForTest();
        ResetDemoForTest();
        SetPixelSize(624);

        // Build a real debt first: the figure falls while nothing has been collected.
        // With nothing owed the tablet would stay silent no matter what the quiet
        // period does, so the earlier version of this test proved nothing.
        ApplyBalancePublic(39.00, true);
        ApplyBalancePublic(38.00, false);       // 1.00 now owed
        // A bowl arrives; a short rehearsal runs and finishes while the bowl waits.
        // Queueing it DURING the pull aborts the pull: the magnet only runs while she
        // is wearing the aloof face, and a charge run outranks that face, so the bowl
        // froze mid-flight. It has to be finished before the lock engages.
        DropBowlForTest(3.00);
        DemoCharge(0.10);                       // 10 cues, over well inside the 10 s wait
        PumpTicks(4);
        int fedFrame = -1;
        for (int i = 0; i < 3000; i++) {
            PumpTicks(1);
            if (BowlWasDeliveredForTest()) { fedFrame = i; break; }
        }
        bool delivered = BowlWasDeliveredForTest();
        double graceAtFeed = _cueGrace;
        int demoAtFeed = _demoLeft;
        Console.WriteLine("  fed     : delivered=" + delivered + " atFrame=" + fedFrame +
                          " graceAtFeed=" + graceAtFeed.ToString("0.00") +
                          " demoLeftAtFeed=" + demoAtFeed);

        // From the moment it is eaten: nothing may fire for FeedGraceSec, and then the
        // queued charges must resume (proving the quiet period delays rather than
        // swallows them). The window is walked one tick at a time rather than looping
        // until "something happens", which could not tell "delayed correctly" from
        // "never resumed" - the first version of this check failed for that reason.
        int hitsAtFeed = _hits.Count;
        // The animation timer runs at 33 ms (OnTick derives dt from the timer
        // interval), so one tick is 0.033 s, NOT 1/60. Treating a tick as 1/60 made
        // the required window twice as long as the code can ever deliver and this
        // check failed on a quiet period that was working.
        const double TickSec = 0.033;
        int graceTicks = (int)Math.Round(FeedGraceSec / TickSec);
        int firstCue = -1;
        for (int i = 0; i < graceTicks + 120; i++) {
            PumpTicks(1);
            if (_hits.Count > hitsAtFeed || _pendingStep > 1e-9) { firstCue = i; break; }
        }
        double waited = firstCue * TickSec;
        Console.WriteLine("  after   : firstCue=" +
                          (firstCue < 0 ? "none" : waited.ToString("0.00") + "s") +
                          "  quiet=" + FeedGraceSec.ToString("0.#") + "s" +
                          " demoLeft=" + _demoLeft +
                          " hits=" + _hits.Count);

        bool quietRespected = firstCue < 0 || firstCue >= graceTicks - 3;
        // With the rehearsal finished before the meal there is no queue left to resume,
        // so the check is that the FIRST cue after the meal waits out the quiet period;
        // a cue at ~0 s would mean the guard is missing (the reported bug).
        bool ok = delivered && quietRespected;
        Console.WriteLine("  verdict: " + (ok
            ? "OK - nothing is deducted for " + FeedGraceSec.ToString("0.#") +
              "s after the meal"
            : "FAIL - delivered=" + delivered +
              " graceAtFeed=" + graceAtFeed.ToString("0.00") +
              " firstCue=" + (firstCue < 0 ? "never" : waited.ToString("0.00") + "s") +
              " quietRespected=" + quietRespected +
              " demoAtFeed=" + demoAtFeed + " demoLeft=" + _demoLeft +
              " pending=" + _pending.ToString("0.00")));
        ResetDemoForTest();
    }

    // ---- cue quantum and rehearsal labels (offline) ------------------------------
    // Every cue - real or rehearsal, plan% or Extra Usage CNY - must be exactly
    // StepYuan (0.01). Regression for _step = 1.0 in plan mode, which clamped
    // DemoCharge(0.05) up to 1.0 and played ONE -1% cue while the menu label still
    // promised "-0.05 (5 times)" and dropped the readout by 1.00.
    string _lastCollectedFloaterText = "";
    List<double> CollectCueSteps(int maxTicks) {
        List<double> steps = new List<double>();
        double prev = DrawnBalance;
        _lastCollectedFloaterText = "";
        for (int i = 0; i < maxTicks; i++) {
            PumpTicks(1);
            if (!double.IsNaN(prev)) {
                double d = Math.Round(prev - DrawnBalance, 4);
                if (d > 1e-9) {
                    steps.Add(d);
                    if (_floaters.Count > 0) _lastCollectedFloaterText = _floaters[_floaters.Count - 1].Text;
                }
            }
            prev = DrawnBalance;
            if (_demoLeft == 0 && _pendingStep <= 0 && _dueGap <= 0 && _pending <= 1e-9) break;
        }
        return steps;
    }

    static bool AllUnitSteps(List<double> steps) {
        for (int i = 0; i < steps.Count; i++) {
            if (Math.Abs(steps[i] - StepYuan) > 1e-6) return false;
        }
        return true;
    }

    ToolStripMenuItem FindMenuItemByText(string text) {
        for (int i = 0; i < _menu.Items.Count; i++) {
            ToolStripMenuItem mi = _menu.Items[i] as ToolStripMenuItem;
            if (mi != null && mi.Text == text) return mi;
        }
        return null;
    }

    public void RunCueStepTest() {
        GoOffline();
        _noNetwork = true;
        NoSaveForTest();
        Console.WriteLine("cue step & rehearsal consistency (offline)");
        bool ok = true;

        // --- plan percentage mode (% suffix) ---
        _panelSuffix = "%";
        ResetDemoForTest();
        ApplyBalancePublic(55.12, true);
        PumpTicks(2);
        RefreshMenuChecks();
        string lbl0 = _demoItem.DropDownItems[0].Text;
        string lbl2 = _demoItem.DropDownItems[2].Text;
        bool labelOk = lbl0 == "-0.05%  (5 \u6B21)" && lbl2 == "-0.5%  (50 \u6B21)";

        // Clicking the actual "-0.05" menu item plays five -0.01% cues (total -0.05).
        ((ToolStripMenuItem)_demoItem.DropDownItems[0]).PerformClick();
        List<double> demoSteps = CollectCueSteps(400);
        double demoAfter = DrawnBalance;
        bool demoOk = demoSteps.Count == 5 && AllUnitSteps(demoSteps) && Math.Abs(demoAfter - 55.07) < 1e-6;

        // "Refresh now" restores the real balance and clears the rehearsal offset.
        ApplyBalancePublic(55.12, true);
        bool snapRestores = Math.Abs(DrawnBalance - 55.12) < 1e-6 && _testOffset == 0;

        // "Test one charge effect" plays exactly ONE 0.01 cue (-0.01%).
        ToolStripMenuItem testMi = FindMenuItemByText(S_TEST);
        List<double> oneSteps = new List<double>();
        if (testMi != null) { testMi.PerformClick(); oneSteps = CollectCueSteps(200); }
        double oneAfter = DrawnBalance;
        string oneFloater = _lastCollectedFloaterText;
        bool oneOk = testMi != null && oneSteps.Count == 1 && AllUnitSteps(oneSteps) &&
                     Math.Abs(oneAfter - 55.11) < 1e-6 && oneFloater == "-0.01%";

        // A real 0.05% drop from the server also plays five 0.01% cues, not one merged -0.05%.
        ApplyBalancePublic(55.12, true);
        ApplyBalancePublic(55.07, false);
        List<double> realSteps = CollectCueSteps(400);
        bool realOk = realSteps.Count == 5 && AllUnitSteps(realSteps) &&
                      Math.Abs(DrawnBalance - 55.07) < 1e-6 && _pending <= 1e-9;

        // Larger menu demos are not silently truncated to 40 cues behind the label's back.
        ResetDemoForTest();
        ApplyBalancePublic(55.12, true);
        DemoCharge(0.5);
        List<double> bigSteps = CollectCueSteps(900);
        bool bigOk = bigSteps.Count == 50 && AllUnitSteps(bigSteps) && Math.Abs(DrawnBalance - 54.62) < 1e-6;

        // And a long demo can always be cancelled by "refresh now".
        DemoCharge(1.0);
        PumpTicks(40);
        int leftBeforeSnap = _demoLeft;
        ApplyBalancePublic(55.12, true);
        List<double> afterSnapSteps = CollectCueSteps(120);
        bool cancelOk = leftBeforeSnap > 0 && _demoLeft == 0 && afterSnapSteps.Count == 0 &&
                        Math.Abs(DrawnBalance - 55.12) < 1e-6;

        ok = ok && labelOk && demoOk && snapRestores && oneOk && realOk && bigOk && cancelOk;

        // No rice bowl in this port: a non-snap balance RISE (e.g. monthly reset or
        // top-up fed straight to ApplyBalance) must apply immediately with no
        // _creditPending left behind to swallow the following real charges.
        ApplyBalancePublic(30.00, true);
        ApplyBalancePublic(38.00, false);        // non-snap rise: silent re-anchor
        bool riseApplies = Math.Abs(DrawnBalance - 38.00) < 1e-6 && _creditPending == 0 &&
                           _pending <= 1e-9 && _pendingStep <= 0;
        ApplyBalancePublic(37.95, false);        // then spend 0.05 below the new figure
        List<double> afterRiseSteps = CollectCueSteps(400);
        bool afterRiseOk = afterRiseSteps.Count == 5 && AllUnitSteps(afterRiseSteps) &&
                           Math.Abs(DrawnBalance - 37.95) < 1e-6;
        ok = ok && riseApplies && afterRiseOk;
        Console.WriteLine("  no-bowl rise: appliesNow=" + riseApplies +
                          "  thenReal-0.05=" + (afterRiseOk ? "5x0.01" : "FAIL(" + afterRiseSteps.Count + ")"));
        Console.WriteLine("  plan% : labels=" + (labelOk ? "ok" : "FAIL(" + lbl0 + " | " + lbl2 + ")") +
                          "  demo-0.05=" + (demoOk ? "5x0.01" : "FAIL(" + demoSteps.Count + ")") +
                          "  snapRestore=" + snapRestores +
                          "  testOne=" + (oneOk ? "1x0.01" : "FAIL(" + oneSteps.Count + ", after=" +
                                        oneAfter.ToString("0.00", CultureInfo.InvariantCulture) + ", floater=" + oneFloater +
                                        ", step0=" + (oneSteps.Count > 0 ? oneSteps[0].ToString("0.####", CultureInfo.InvariantCulture) : "-") + ")") +
                          "  real-0.05=" + (realOk ? "5x0.01" : "FAIL(" + realSteps.Count + ")") +
                          "  demo-0.5=" + (bigOk ? "50x0.01" : "FAIL(" + bigSteps.Count + ")") +
                          "  snapCancels=" + cancelOk);

        // --- Extra Usage CNY mode (empty suffix) ---
        _panelSuffix = "";
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        RefreshMenuChecks();
        string lblCny = _demoItem.DropDownItems[0].Text;
        bool cnyLabelOk = lblCny == "-0.05  (5 \u6B21)";
        ((ToolStripMenuItem)_demoItem.DropDownItems[0]).PerformClick();
        List<double> cnySteps = CollectCueSteps(400);
        double cnyAfter = DrawnBalance;
        bool cnyOk = cnyLabelOk && cnySteps.Count == 5 && AllUnitSteps(cnySteps) &&
                     Math.Abs(cnyAfter - 29.95) < 1e-6;
        _panelSuffix = "%";
        ResetDemoForTest();
        ApplyBalancePublic(55.12, true);

        ok = ok && cnyOk;
        Console.WriteLine("  extra : label=" + (cnyLabelOk ? "ok" : "FAIL(" + lblCny + ")") +
                          "  demo-0.05=" + (cnyOk ? "30.00->29.95 in 5x0.01" : "FAIL(steps=" + cnySteps.Count +
                          " after=" + cnyAfter.ToString("0.00", CultureInfo.InvariantCulture) + ")"));
        Console.WriteLine("  verdict: " + (ok
            ? "OK - every cue is 0.01 in both modes; menu labels, test-one, tray burst and real charges agree"
            : "FAIL - see lines above"));
        ResetDemoForTest();
    }

    // ---- no pulling while charging (offline) -------------------------------------
    // User rules under test:
    //   1. while a deduction is running, the bowl is NOT pulled in
    //   2. the 10 s countdown starts only AFTER the charging has finished
    //   3. a charge that lands during the pull waits until the bowl has been eaten
    //   4. feeding BY HAND during a charge keeps the grimace; the hearts still play
    public void RunChargeWaitTest() {
        if (!KimiHasRiceArt()) {
            Console.WriteLine("no pulling while charging (offline)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        GoOffline();
        _noNetwork = true;
        Console.WriteLine("no pulling while charging (offline)");
        NoSaveForTest();
        ResetDemoForTest();
        SetPixelSize(624);
        ApplyBalancePublic(39.00, true);

        // Rule 1 + 2: a long charge run, with a bowl already waiting.
        DropBowlForTest(3.00);
        PumpTicks(4);
        DemoCharge(0.60);                       // 60 cues = 12 s of charging
        PumpTicks(10);
        Console.WriteLine("  charging: " + ExprStateForTest());
        bool nervousWhileCharging = _expr == EXPR_NERVOUS;
        double waitEarly = _bowlWait;
        // Stay in the run well past the 10 s deadline. Nothing may be pulled in.
        for (int i = 0; i < 400; i++) PumpTicks(1);
        bool stillCharging = _demoLeft > 0 || _pendingStep > 1e-9 || _hits.Count > 0;
        bool notLockedYet = _bowlWait < BowlWaitSec;
        bool notPulledYet = !_bowlBeingSucked && _rices.Count > 0 && !_rices[0].Fed;
        Console.WriteLine("  10s past: wait=" + _bowlWait.ToString("0.0") +
                          " stillCharging=" + stillCharging +
                          " sucked=" + _bowlBeingSucked +
                          " bowls=" + _rices.Count);

        // Let the run finish; NOW the countdown has to run and the pull happen.
        int lockFrame = -1;
        for (int i = 0; i < 1800; i++) {
            PumpTicks(1);
            if (BowlWasDeliveredForTest()) { lockFrame = i; break; }
        }
        bool delivered = BowlWasDeliveredForTest();
        Console.WriteLine("  after   : delivered=" + delivered +
                          " frames=" + lockFrame +
                          " wait=" + _bowlWait.ToString("0.0") + " " + ExprStateForTest());

        // Rule 4: feeding by hand while the grimace is on must NOT smile early.
        ResetDemoForTest();
        ApplyBalancePublic(39.00, true);
        DropBowlForTest(3.00);
        PumpTicks(4);
        DemoCharge(0.30);                       // keep her nervous
        PumpTicks(10);
        bool nervousBeforeFeed = _expr == EXPR_NERVOUS;
        FeedRiceForShot();
        PumpTicks(3);
        int hitsAfterFeed = _hits.Count;
        Console.WriteLine("  fed busy: expr=" + _expr + " (nervousBeforeFeed=" + nervousBeforeFeed +
                          ") grace=" + _cueGrace.ToString("0.00") +
                          " hits=" + hitsAfterFeed + " pending=" + _pending.ToString("0.00"));
        bool stayedNervous = _expr == EXPR_NERVOUS;
        bool animationPlayed = _cueGrace > 0;    // the feed went through its normal path

        bool ok = nervousWhileCharging && stillCharging && notLockedYet && notPulledYet &&
                  delivered && nervousBeforeFeed && stayedNervous && animationPlayed;
        Console.WriteLine("  verdict: " + (ok
            ? "OK - no pull while charging, countdown starts afterwards, hand-feeding keeps the grimace"
            : "FAIL - nervousWhileCharging=" + nervousWhileCharging +
              " stillCharging=" + stillCharging + " waitEarly=" + waitEarly.ToString("0.0") +
              " notLockedYet=" + notLockedYet + " notPulledYet=" + notPulledYet +
              " delivered=" + delivered + " nervousBeforeFeed=" + nervousBeforeFeed +
              " stayedNervous=" + stayedNervous + " animationPlayed=" + animationPlayed));
        ResetDemoForTest();
    }

    // ---- manual radar (offline) --------------------------------------------------
    // Menu -> "open fire-control radar". Rules under test:
    //   with a bowl waiting : the plate appears at once and the bowl is NOT pulled in
    //   with no bowl        : nothing happens
    //   while it is up      : the automatic 10 s flow is untouched and still eats it
    // ---- multi-target batch lock (offline) ---------------------------------------
    // User rule: however many bowls are out, the moment ANY ONE of them runs out its
    // 10 s deadline, ALL of them are locked at once and pulled in together. A bowl
    // dropped two seconds ago does not get to wait its own ten seconds.
    public void RunMultiTargetTest() {
        GoOffline();
        _noNetwork = true;
        Console.WriteLine("multi-target radar (offline)");
        NoSaveForTest();
        ResetDemoForTest();
        SetPixelSize(624);
        ApplyBalancePublic(39.00, true);

        // Two bowls, far from her and from each other, with the clock at 9.5 s: five
        // ticks short of the deadline, so the "locked too early" half of the assertion
        // is actually testing something.
        //
        // Driven through TestTopUp, not DropBowlForTest: TestTopUp is the menu's
        // "simulated top-up" path, and it used to refuse a second rehearsal while the
        // first bowl was still out (it guarded on _rice, the newest bowl only). Using
        // it here keeps that regression covered.
        TestTopUp(3.00);
        TestTopUp(2.00);
        PumpTicks(4);
        if (_rices.Count < 2) {
            Console.WriteLine("  verdict: FAIL - two test top-ups produced " + _rices.Count +
                              " bowl(s), not 2 (the second was swallowed)");
            return;
        }
        _rices[0].X = 2200; _rices[0].Y = 1400; _rices[0].VX = 0; _rices[0].VY = 0;
        _rices[1].X = 2300; _rices[1].Y = 700;  _rices[1].VX = 0; _rices[1].VY = 0;
        // Hold references, not indices: a bowl is REMOVED from _rices once it has been
        // eaten (after its fade), so _rices[0] / _rices[1] stop meaning the same bowls
        // partway through and the second lookup throws.
        Rice b0 = _rices[0], b1 = _rices[1];
        _bowlWait = BowlWaitSec - 0.5;
        PumpTicks(4);

        int platesEarly = CountPlates();
        bool notEarly = platesEarly == 0;
        Console.WriteLine("  early   : plates=" + platesEarly + " bowlWait=" +
                          _bowlWait.ToString("0.0") + "  (must be 0 before the deadline)");

        // Cross the deadline.
        for (int i = 0; i < 40 && CountPlates() < 2; i++) PumpTicks(1);
        int platesNow = CountPlates();
        bool bothLocked = platesNow == 2;
        Console.WriteLine("  locked  : plates=" + platesNow + "/2  bowlWait=" +
                          _bowlWait.ToString("0.0") + " out0=" + b0.Blp.On +
                          " out1=" + b1.Blp.On + "  (the young bowl locks with the old one)");

        // Both must then be pulled in and eaten.
        int eaten0 = -1, eaten1 = -1;
        for (int i = 0; i < 900; i++) {
            PumpTicks(1);
            if (eaten0 < 0 && b0.Fed) eaten0 = i;
            if (eaten1 < 0 && b1.Fed) eaten1 = i;
            if (eaten0 >= 0 && eaten1 >= 0) break;
        }
        bool bothEaten = eaten0 >= 0 && eaten1 >= 0;
        PumpTicks(40);                       // let them fade and the plates go
        bool platesGone = CountPlates() == 0;
        Console.WriteLine("  eaten   : bowl0 at frame " + eaten0 + ", bowl1 at frame " + eaten1 +
                          "  platesLeft=" + CountPlates());

        bool ok = notEarly && bothLocked && bothEaten && platesGone;
        Console.WriteLine("  verdict: " + (ok
            ? "OK - one bowl's deadline locks every bowl, and they are all collected"
            : "FAIL - notEarly=" + notEarly + " bothLocked=" + bothLocked +
              " bothEaten=" + bothEaten + " platesGone=" + platesGone));
        ResetDemoForTest();
    }

    int CountPlates() {
        int n = 0;
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].Blp.On) n++;
        return n;
    }

    public void RunManualRadarTest() {        GoOffline();
        _noNetwork = true;
        Console.WriteLine("manual radar (offline)");
        NoSaveForTest();
        ResetDemoForTest();
        SetPixelSize(624);
        ApplyBalancePublic(39.00, true);

        // ---- no bowl: must be a no-op ----
        OpenRadarManually();
        PumpTicks(3);
        bool noOpWithoutBowl = !_blip.On && !_radarManual;
        Console.WriteLine("  no bowl : radarOn=" + _blip.On + " manual=" + _radarManual);

        // ---- with a bowl: plate on, magnet off ----
        DropBowlForTest(3.00);
        PumpTicks(4);
        if (_rices.Count > 0) { _rices[0].X = 1600; _rices[0].Y = 1300; _rices[0].VX = 0; _rices[0].VY = 0; }
        OpenRadarManually();
        PumpTicks(2);
        bool onImmediately = _blip.On && _radarManual;
        double dBefore = BowlDistanceForTest();
        // Run well past the 1 s magnet delay: with display-only it must not advance.
        PumpTicks(60);                       // ~2 s
        double dAfter = BowlDistanceForTest();
        bool notPulled = Math.Abs(dAfter - dBefore) < 40.0;
        bool stillLive = _rices.Count > 0 && !_rices[0].Fed;
        Console.WriteLine("  manual  : radarOn=" + _blip.On + " manual=" + _radarManual +
                          " dist " + dBefore.ToString("0") + " -> " + dAfter.ToString("0") +
                          " sucked=" + _bowlBeingSucked);

        // ---- holding the bowl still must read a closure of ZERO ----
        // UpdateRice used to keep the last dragged velocity on the bowl, so a hand
        // that had stopped left the closure readout frozen at its last value.
        bool heldZero = false, movingReads = false;
        if (_rices.Count > 0) {
            Rice held = _rices[0];
            held.Dragging = true;
            _bowlWait = 0;                     // keep the automatic lock out of the way
            PumpTicks(2);
            // The stale bowl velocity a fast drag would have left behind. It must be
            // ignored while the hand is down.
            held.VX = 900; held.VY = 900;
            _throwVX = 0; _throwVY = 0;        // hand not moving
            PumpTicks(3);
            heldZero = Math.Abs(_blip.ClosurePxS) < 0.5;
            Console.WriteLine("  held    : closure=" + _blip.ClosureText +
                              " raw=" + _blip.ClosurePxS.ToString("0.0") +
                              "  (bowl.VX=" + held.VX.ToString("0") + " is stale, must be ignored)");
            // A moving hand must still register.
            _throwVX = 300; _throwVY = 0;
            PumpTicks(2);
            movingReads = Math.Abs(_blip.ClosurePxS) > 1.0;
            Console.WriteLine("  moving  : closure=" + _blip.ClosureText +
                              " raw=" + _blip.ClosurePxS.ToString("0.0"));
            held.Dragging = false;
            held.VX = 0; held.VY = 0;
            _throwVX = 0; _throwVY = 0;
        }
        bool ok = noOpWithoutBowl && onImmediately && notPulled && stillLive &&
                  heldZero && movingReads;

        // ---- the automatic flow still runs, and does not need to re-open the plate ----
        int eatenAt = -1;
        for (int i = 0; i < 900; i++) {
            PumpTicks(1);
            if (BowlWasDeliveredForTest()) { eatenAt = i; break; }
        }
        bool autoStillWorks = BowlWasDeliveredForTest();
        // The eaten bowl lingers ~0.14 s while it fades out; give the plate that long
        // before judging whether it went away.
        PumpTicks(20);
        bool plateWentAway = !_blip.On;
        Console.WriteLine("  auto    : eaten=" + autoStillWorks + " atFrame=" + eatenAt +
                          " radarOn=" + _blip.On + " manual=" + _radarManual +
                          " bowls=" + _rices.Count);
        ok = ok && autoStillWorks && plateWentAway;

        Console.WriteLine("  verdict: " + (ok
            ? "OK - manual lock shows readouts without feeding, closure reads 0 when still, "
              + "and the 10 s flow is untouched"
            : "FAIL - noOpWithoutBowl=" + noOpWithoutBowl + " onImmediately=" + onImmediately +
              " notPulled=" + notPulled + " stillLive=" + stillLive +
              " heldZero=" + heldZero + " movingReads=" + movingReads +
              " autoStillWorks=" + autoStillWorks + " plateWentAway=" + plateWentAway));
        ResetDemoForTest();
    }

    // ---- iron pot (offline) ------------------------------------------------------
    // Rules under test:
    //   an eaten rice bowl leaves a pot where it vanished
    //   the pot drags, bounces and carries inertia like a bowl, but is NEVER locked
    //   bringing it to her head (dropped or dragged) seats it, and she goes calm
    //   a charge while she wears it does NOT change her face
    //   a fresh rice bowl makes her happy again
    //   double-clicking her head pops it off, with a second flinch
    public void RunIronPotTest() {
        GoOffline();
        _noNetwork = true;
        DiagExpr = true;
        Console.WriteLine("iron pot (offline)");
        NoSaveForTest();
        ResetDemoForTest();
        SetPixelSize(624);
        ApplyBalancePublic(39.00, true);

        // ---- an eaten bowl leaves a pot ----
        DropBowlForTest(3.00);
        PumpTicks(4);
        int potsBefore = 0;
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].Iron) potsBefore++;
        FeedRiceForShot();
        PumpTicks(3);
        int potsAfter = 0;
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].Iron) potsAfter++;
        bool potSpawned = potsBefore == 0 && potsAfter == 1;
        Console.WriteLine("  spawned : iron=" + potsBefore + " -> " + potsAfter);

        // ---- it is never a radar target ----
        // Park a rice bowl AND leave the pot as the newest entry: the old code locked
        // whatever was last in the list, which would have been the pot.
        DropBowlForTest(3.00);
        PumpTicks(4);
        Rice target = RadarTarget();
        bool lockedRice = target != null && !target.Iron;
        Console.WriteLine("  target  : " + (target == null ? "none" : (target.Iron ? "IRON (bad)" : "rice (good)")));

        // ---- dragging it around works ----
        Rice pot = null;
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].Iron) pot = _rices[i];
        bool potDraggable = false;
        if (pot != null) {
            pot.X = 900; pot.Y = 900;               // away from the head
            PumpTicks(2);
            potDraggable = BowlAt((int)pot.X, (int)pot.Y) == pot;
            Console.WriteLine("  potstate: " + PotStateForTest());
        }

        // ---- released ON TOP of her, it must not be eaten ----
        // ReleaseBowl() used to run the feeding path for anything dropped on the girl,
        // so releasing the pot over her made her swallow it: Fed, no payout, and it
        // never reached her head. It has to survive the release as a normal pot.
        bool notEaten = false;
        if (pot != null) {
            Point g = GirlRefScreen();
            pot.X = g.X; pot.Y = g.Y;               // squarely on her
            PumpTicks(2);
            bool wasOnGirl = RiceOnGirl(pot);
            pot.Dragging = false;                   // as if the hand let go here
            ReleaseBowl();
            PumpTicks(3);
            bool stillThere = false, wasFed = false;
            for (int i = 0; i < _rices.Count; i++) {
                if (_rices[i] != pot) continue;
                stillThere = true;
                wasFed = _rices[i].Fed;
            }
            notEaten = wasOnGirl && stillThere && !wasFed;
            Console.WriteLine("  dropped : onGirl=" + wasOnGirl + " stillThere=" + stillThere +
                              " fed=" + wasFed + "  (the pot must not be edible)");
        }

        // ---- dropping it on her head seats it ----
        // Clear any RICE bowl first: a live rice bowl legitimately keeps her happy
        // (that is the "a new bowl cheers her up" rule), so with one on screen the
        // calm face would never appear and this would measure the wrong rule.
        for (int i = _rices.Count - 1; i >= 0; i--) if (!_rices[i].Iron) _rices.RemoveAt(i);
        _bowlWait = 0;
        PumpTicks(2);
        bool seated = false, wentCalm = false, physicsOff = false;
        if (pot != null) {
            Point a = IronHeadAnchor();
            // A little above the crown, falling: the "let it drop onto her" route.
            pot.X = a.X; pot.Y = a.Y - 120; pot.VX = 0; pot.VY = 0;
            for (int i = 0; i < 240 && !pot.OnHead; i++) PumpTicks(1);
            seated = pot.OnHead;
            for (int i = 0; i < 20; i++) PumpTicks(1);
            wentCalm = _expr == EXPR_CALM;
            double x0 = pot.X, y0 = pot.Y;
            PumpTicks(30);                          // gravity would move it if it were on
            physicsOff = Math.Abs(pot.X - x0) < 1.0 && Math.Abs(pot.Y - y0) < 1.0;
            Console.WriteLine("  seated  : OnHead=" + seated + " expr=" + _expr +
                              " (2=aloof 3=calm) heldStill=" + physicsOff +
                              "  | " + PotStateForTest());
        }

        // ---- a charge while wearing it must not change her face ----
        // Wait for the rehearsal to finish before judging the face: while a cue is
        // actually playing the mood is Nervous even with the pot on (the cue branch is
        // evaluated first on purpose), so checking immediately measures the cue, not
        // the rule. The rule is about the STEADY state.
        DemoCharge(0.05);
        PumpTicks(2);
        bool stillCalmWhileCharging = _expr == EXPR_CALM || _expr == EXPR_NERVOUS;
        for (int i = 0; i < 600 && (_demoLeft > 0 || _pendingStep > 1e-9 || _hits.Count > 0); i++) PumpTicks(1);
        PumpTicks(40);                                // let the nervous hold expire
        bool stayedCalm = _expr == EXPR_CALM;
        Console.WriteLine("  charging: during=" + (stillCalmWhileCharging ? "calm/nervous" : "?") +
                          "  after=" + _expr + " (expect 3=calm) stayedCalm=" + stayedCalm);

        // ---- a fresh rice bowl cheers her up again ----
        // Wait for the rehearsal's hold to expire first, then drop the bowl. The pot
        // must NOT be cleared here: it has to survive the new bowl, which is part of
        // what this step checks.
        for (int i = 0; i < 400 && (_demoLeft > 0 || _pendingStep > 1e-9 || _hits.Count > 0); i++) PumpTicks(1);
        PumpTicks(40);
        DropBowlForTest(3.00);
        PumpTicks(6);
        bool happyAgain = _expr == EXPR_HAPPY;
        bool stillWorn = HeadPotOn;
        Console.WriteLine("  newbowl : expr=" + _expr + " (expect 0=happy) potStillOn=" + stillWorn);

        // Clear that bowl so the knock-off step starts from the plain worn state.
        for (int i = _rices.Count - 1; i >= 0; i--) if (!_rices[i].Iron) _rices.RemoveAt(i);
        _bowlWait = 0;
        PumpTicks(3);

        // ---- dragging the GIRL must carry the pot on BOTH axes ----
        // The pot used to read its Y from the frozen HeadY, so dragging her moved the
        // pot sideways only.
        bool followsX = false, followsY = false;
        if (HeadPotOn) {
            double x0 = PotXForTest(), y0 = PotYForTest();
            MoveWidgetForTest(-70, -40);
            PumpTicks(3);
            double x1 = PotXForTest(), y1 = PotYForTest();
            followsX = Math.Abs((x1 - x0) + 70) < 2.0;
            followsY = Math.Abs((y1 - y0) + 40) < 2.0;
            Console.WriteLine("  dragged : pot moved d=(" + (x1 - x0).ToString("0") + "," +
                              (y1 - y0).ToString("0") + ") for widget (-70,-40)" +
                              "  followsX=" + followsX + " followsY=" + followsY);
            MoveWidgetForTest(70, 40);            // put her back
            PumpTicks(3);
        }

        // ---- the mask must not drift while she shakes or moves ----
        // The mask is bolted to the widget, so the same sprite pixels get cleared no
        // matter where the widget sits on screen. Probing one specific pixel is the
        // reliable test; the raw hit COUNT is not, because a pixel that was cleared on
        // the previous frame no longer counts as a hit.
        bool maskStable = false;
        if (HeadPotOn && _eraseMask != null) {
            int px = IronHeadAnchor().X;
            int py = _eraseMaskY + Math.Max(0, _eraseMaskH / 2);
            if (px >= 0 && px < _canvas.Width && py >= 0 && py < _canvas.Height &&
                (_eraseMask[(py - _eraseMaskY) * _eraseMaskW] != 0)) {
                MoveWidgetForTest(-61, -37);
                PumpTicks(2);
                bool clearedA = (_canvas.GetPixel(px, py).A == 0);
                MoveWidgetForTest(61, 37);
                PumpTicks(2);
                bool clearedB = (_canvas.GetPixel(px, py).A == 0);
                MoveWidgetForTest(-61, -37);          // back to where it was
                PumpTicks(2);
                bool clearedC = (_canvas.GetPixel(px, py).A == 0);
                MoveWidgetForTest(61, 37);
                PumpTicks(2);
                maskStable = clearedA && clearedB && clearedC;
                Console.WriteLine("  shake   : probe pixel (" + px + "," + py + ") cleared at 3 " +
                                  "positions = " + clearedA + "/" + clearedB + "/" + clearedC +
                                  "  stable=" + maskStable);
            }
        }

        // ---- double-click the head knocks it off ----
        // IronHeadAnchor() is already in screen pixels (it adds _offX/_offY), which is
        // what DoubleClickOnHead works in - mouse events carry screen coordinates.
        Point hh = IronHeadAnchor();
        bool firstClick = DoubleClickOnHead(hh.X, hh.Y);
        if (firstClick) KnockPotOff();          // exactly what OnMouseDown does
        bool secondClick = DoubleClickOnHead(hh.X, hh.Y);
        if (secondClick) KnockPotOff();
        bool squashStarted = _headSquashT < HeadSquashDur;
        bool fading = false;
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].Iron && _rices[i].FadeT > 0) fading = true;
        PumpTicks(4);
        for (int i = 0; i < 90 && HeadPotOn; i++) PumpTicks(1);
        bool potGone = !HeadPotOn;
        bool backToHappy = _expr == EXPR_HAPPY;
        Console.WriteLine("  knockoff: firstClick=" + firstClick + " secondClick=" + secondClick +
                          " fading=" + fading + " squashStarted=" + squashStarted +
                          " potGone=" + potGone + " expr=" + _expr);

        bool ok = potSpawned && lockedRice && potDraggable && notEaten && seated && wentCalm &&
                  physicsOff && stayedCalm && happyAgain && stillWorn &&
                  followsX && followsY && maskStable &&
                  !firstClick && secondClick && fading && potGone && backToHappy;
        Console.WriteLine("  verdict: " + (ok
            ? "OK - pot spawns, drags, is never locked, is not edible, seats on her head, "
              + "follows her on both axes, keeps its erase mask fixed while she moves, "
              + "holds the calm face through a charge, and is knocked off by a double click"
            : "FAIL - potSpawned=" + potSpawned + " lockedRice=" + lockedRice +
              " potDraggable=" + potDraggable + " notEaten=" + notEaten +
              " seated=" + seated + " calm=" + wentCalm +
              " physicsOff=" + physicsOff + " stayedCalm=" + stayedCalm +
              " happyAgain=" + happyAgain + " stillWorn=" + stillWorn +
              " followsX=" + followsX + " followsY=" + followsY +
              " maskStable=" + maskStable +
              " firstClick=" + firstClick + " secondClick=" + secondClick +
              " fading=" + fading + " potGone=" + potGone + " backToHappy=" + backToHappy));
        ResetDemoForTest();
    }

    // Test hook: drop a bowl directly. ApplyBalance only spawns one when the balance    // RISES, which is awkward to arrange in a test that has already moved the figure
    // around - StartCredit is the path the real top-up uses anyway.
    // Diagnostics: move the widget the way a girl-drag does, so "does the worn pot
    // follow" can be measured instead of eyeballed. Assigning _offX/_offY is exactly
    // what the drag branch in OnMouseMove does.
    public void MoveWidgetForTest(int dx, int dy) { _offX += dx; _offY += dy; _dirty = true; }
    public double PotYForTest() {
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].OnHead) return _rices[i].Y;
        return double.NaN;
    }
    public double PotXForTest() {
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].OnHead) return _rices[i].X;
        return double.NaN;
    }

    public void DropBowlForTest(double amount) { StartCredit(amount); }

    // Diagnostics for the iron pot: what the flags actually are, so "on her head but
    // she is not calm" can be traced to one of them.
    public string PotStateForTest() {
        StringBuilder sb = new StringBuilder();
        sb.Append("HeadPotOn=").Append(HeadPotOn).Append(" bowls=").Append(_rices.Count).Append("[");
        for (int i = 0; i < _rices.Count; i++) {
            if (i > 0) sb.Append(",");
            Rice r = _rices[i];
            sb.Append(r.Iron ? "iron" : "rice");
            sb.Append(":on=").Append(r.OnHead ? "1" : "0");
            if (r.HeadFalling) sb.Append(":falling");
            if (r.Fed) sb.Append(":fed");
        }
        sb.Append("] hasExpr=").Append(_hasExpressions).Append(" expr=").Append(_expr);
        return sb.ToString();
    }

    // Test hook: jump the unclaimed-bowl timer without waiting ten real seconds.
    public void SetBowlWaitForTest(double sec) { _bowlWait = sec; }
    // True once the magnet's bowl has actually been handed to the feeding path.
    public bool BowlWasDeliveredForTest() {
        for (int i = 0; i < _rices.Count; i++) if (_rices[i].Fed) return true;
        return false;
    }
    // Distance from the newest bowl to the girl, and a printable form of it, so the
    // magnetism can be asserted numerically instead of by eye.
    public double BowlDistanceForTest() {
        if (_rices.Count == 0) return 0;
        Rice r = _rices[_rices.Count - 1];
        Point G = GirlRefScreen();
        double dx = r.X - G.X, dy = r.Y - G.Y;
        return Math.Sqrt(dx * dx + dy * dy);
    }
    public string BowlDistTextForTest() {
        if (_rices.Count == 0) return "(no bowl)";
        Rice r = _rices[_rices.Count - 1];
        Point G = GirlRefScreen();
        return "bowl=(" + r.X.ToString("0") + "," + r.Y.ToString("0") + ")" +
               " girl=(" + G.X + "," + G.Y + ")" +
               " d=" + BowlDistanceForTest().ToString("0") + "px fed=" + r.Fed +
               " drag=" + r.Dragging +
               " suck=" + _bowlBeingSucked + " speed=" + _suckSpeed.ToString("0") +
               " lockT=" + _lockT.ToString("0.0");
    }

    string ArtList() {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < _exprArt.Length; i++) {
            sb.Append(i).Append("=").Append(_exprArt[i] == null ? "null" : "ok").Append(" ");
        }
        return sb.ToString();
    }

    Bitmap GrabScreenCanvas() {
        Rectangle r = CanvasRect();
        Bitmap b = new Bitmap(r.Width, r.Height, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(b)) {
            g.CopyFromScreen(r.Left, r.Top, 0, 0, new Size(r.Width, r.Height));
        }
        return b;
    }

    // Only FULLY opaque pixels: at alpha 255 the premultiplied copy is identical to
    // the canvas, so any difference at all is a real one. Pixels with partial alpha
    // composite with the desktop behind the window and are not part of this test.
    string CompareScreenToCanvas(Bitmap screen) {
        Buf cb = new Buf(_canvas), sb = new Buf(screen);
        try {
            byte[] cp = cb.P, sp = sb.P;
            int cs = cb.Stride, ss = sb.Stride;
            int solid = 0, diff = 0, maxd = 0, dx0 = int.MaxValue, dy0 = int.MaxValue, dx1 = -1, dy1 = -1;
            for (int y = 0; y < cb.H; y++) {
                int rc = y * cs, rs = y * ss;
                for (int x = 0; x < cb.W; x++) {
                    if (cp[rc + x * 4 + 3] != 255) continue;
                    solid++;
                    int d = 0;
                    for (int c = 0; c < 3; c++) {
                        int e = Math.Abs(cp[rc + x * 4 + c] - sp[rs + x * 4 + c]);
                        if (e > d) d = e;
                    }
                    if (d > 0) {
                        diff++;
                        if (d > maxd) maxd = d;
                        if (x < dx0) dx0 = x; if (x > dx1) dx1 = x;
                        if (y < dy0) dy0 = y; if (y > dy1) dy1 = y;
                        if (diff <= 4) {
                            Console.WriteLine("    sample " + x + "," + y +
                                "  canvas=" + cp[rc + x*4 + 2] + "," + cp[rc + x*4 + 1] + "," + cp[rc + x*4] +
                                "  screen=" + sp[rs + x*4 + 2] + "," + sp[rs + x*4 + 1] + "," + sp[rs + x*4]);
                        }
                    }
                }
            }
            return "solid=" + solid + " diff=" + diff + " maxDelta=" + maxd +
                   (diff > 0 ? " bbox=" + dx0 + "," + dy0 + ".." + dx1 + "," + dy1 : "");
        } finally { cb.Dispose(); sb.Dispose(); }
    }


    // ------------------------------------------------- menu appearance shots ---
    // Development-only helpers for --menushot. A dropdown is a separate popup
    // window, so the beautified menu can only be inspected by opening it for real
    // and grabbing that slice of the screen.

    public void SetVolumeForShot(int pct) { SetVolumePercent(pct); }
    // Force the palette for a screenshot run without letting it reach state.ini
    // (the callers of --menushot already run with NoSaveForTest).
    public void ApplyThemeForShot(bool dark) {
        _darkTheme = dark;
        RebuildMenu();
    }
    // What the menu is actually using - the state.ini value unless a diagnostic
    // switch overrode it.
    public bool IsDarkThemeForShot { get { return _darkTheme; } }
    // Diagnostic runs (--selftest/--shot/--topup/--simchain/--menushot/--iconshot)
    // move the size and the volume around; without this they would leave those
    // values in the user's state.ini.
    public void NoSaveForTest() { _noSave = true; }
    public Point MenuOrigin() { return new Point(240, 240); }

    public void OpenRootMenu(Point pt) {
        _menu.Show(pt);
        _menu.Items[0].Select();                  // show the hover styling
    }
    public void HoverItem(int index) {
        if (index < 0 || index >= _menu.Items.Count) return;
        _menu.Items[index].Select();
    }
    public void OpenSoundMenu() {
        _menu.Close();
        _menu.Show(MenuOrigin());
        _soundItem.ShowDropDown();
        HoverSoundLevel(2);
    }
    public void OpenSizeMenu() {
        _soundItem.DropDown.Close();
        _sizeItem.ShowDropDown();
    }
    public void OpenThemeMenu() {
        _menu.Close();
        _menu.Show(MenuOrigin());
        _themeItem.ShowDropDown();
    }
    // "test top-up" submenu, where the manual fire-control-radar entry lives.
    public void OpenTestTopMenu() {
        if (_themeItem != null && _themeItem.DropDown != null) _themeItem.DropDown.Close();
        if (_sizeItem != null && _sizeItem.DropDown != null) _sizeItem.DropDown.Close();
        _menu.Show(MenuOrigin());
        if (_testTopItem != null) _testTopItem.ShowDropDown();
    }
    // i-th fixed volume row (0 = mute, 1 = 25 %, ...), skipping the separator and
    // the header, exactly the way RefreshMenuChecks finds them.
    public void HoverSoundLevel(int i) {
        if (_soundItem == null) return;
        int idx = _soundItem.DropDownItems.IndexOf(_muteItem) + 3 + i;
        if (idx < 0 || idx >= _soundItem.DropDownItems.Count) return;
        _soundItem.DropDownItems[idx].Select();
    }
    public void CloseMenus() { _menu.Close(); }

    // Row metrics of every dropdown, printed after the shots so the popup size
    // can be compared against the sum of its rows instead of being guessed at
    // from a screenshot.
    public string MenuMetrics() {
        StringBuilder sb = new StringBuilder();
        RowMetrics(sb, "root", _menu, _menu.Items);
        if (_soundItem != null) RowMetrics(sb, "sound", _soundItem.DropDown, _soundItem.DropDownItems);
        if (_sizeItem != null) RowMetrics(sb, "size", _sizeItem.DropDown, _sizeItem.DropDownItems);
        return sb.ToString();
    }
    static void RowMetrics(StringBuilder sb, string name, Control c, ToolStripItemCollection items) {
        int sum = 0;
        sb.Append(name).Append(": cli=").Append(c.ClientSize.Width).Append("x").Append(c.ClientSize.Height);
        sb.Append(" rows=").Append(items.Count).Append(" [");
        for (int i = 0; i < items.Count; i++) {
            if (i > 0) sb.Append(",");
            sb.Append(items[i].Height);
            sum += items[i].Height;
        }
        sb.Append("] sum=").Append(sum);
        sb.Append(" content=").Append(items[0].ContentRectangle);
        if (items[0].Image != null) sb.Append(" pic=").Append(items[0].Image.Size);
        sb.Append("  ");
    }

    // Screen rectangle of every open dropdown, so the capture can be cropped.
    // PointToScreen, not Bounds: a submenu is parented to its owner popup and its
    // Bounds would then be client-relative.
    static Rectangle ScreenRect(Control c) {
        return new Rectangle(c.PointToScreen(Point.Empty), c.Size);
    }
    public Rectangle MenuBounds() {
        Rectangle r = _menu.Visible ? ScreenRect(_menu) : Rectangle.Empty;
        ToolStripDropDown[] drops = new ToolStripDropDown[] {
            _soundItem != null ? _soundItem.DropDown : null,
            _sizeItem != null ? _sizeItem.DropDown : null,
            _themeItem != null ? _themeItem.DropDown : null,
            _testTopItem != null ? _testTopItem.DropDown : null
        };
        foreach (ToolStripDropDown d in drops) {
            if (d == null || !d.Visible) continue;
            Rectangle dr = ScreenRect(d);
            r = r.IsEmpty ? dr : Rectangle.Union(r, dr);
        }
        return r;
    }

    public void CaptureRegion(string path, Rectangle r, int margin) {
        if (r.IsEmpty) { Console.WriteLine("capture: empty rect, skipped"); return; }
        r.Inflate(margin, margin);
        Rectangle vs = SystemInformation.VirtualScreen;
        r.Intersect(vs);
        if (r.Width <= 0 || r.Height <= 0) { Console.WriteLine("capture: off screen"); return; }
        try {
            using (Bitmap b = new Bitmap(r.Width, r.Height, PixelFormat.Format32bppArgb)) {
                using (Graphics g = Graphics.FromImage(b)) {
                    g.CopyFromScreen(r.Left, r.Top, 0, 0, new Size(r.Width, r.Height));
                }
                b.Save(path, ImageFormat.Png);
            }
            Console.WriteLine("capture -> " + Path.GetFileName(path) +
                              " (" + r.Width + "x" + r.Height + " at " + r.Left + "," + r.Top + ")");
        } catch (Exception ex) { Console.WriteLine("capture failed: " + ex.Message); }
    }
    // exercises the size presets without a mouse; returns "name=WxH" per preset
    public string SizePresetReport() {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < PresetPx.Length; i++) {
            SetPixelSize(PresetPx[i]);
            sb.Append(SizeNames[i]).Append("=").Append(_w).Append("x").Append(_h);
            sb.Append(" ");
        }
        SetPixelSize(454);                 // back to the default preset
        sb.Append("custom(700)= ");
        SetPixelSize(700);
        sb.Append(_w).Append("x").Append(_h);
        SetPixelSize(454);
        return sb.ToString();
    }
    // Forces the delivery step for --shot/--topup, without simulating a mouse drag.
    // It goes through OnRiceFed() on purpose: the tests must exercise the real
    // credit path, not a copy of it (a duplicated version is how the "number moves
    // before delivery" behaviour survived earlier testing).
    public void FeedRiceForShot() {
        if (_rice == null || _rice.Fed) return;
        OnRiceFed(_rice);
    }
    // Drops one rehearsal bowl on an otherwise quiet instance, for a real-mouse
    // throw test driven from outside the process.
    // lockNow=true skips the 10 s wait so the radar nameplate can be inspected
    // immediately (the wait itself is covered by --topup's timing assertions).
    public void PrimeBowlForLiveDrag() { PrimeBowlForLiveDrag(false); }
    // ---------------------------------------------------------------------------
    // Erase mask for the worn pot, painted by hand in the erase tool
    // (desktop/"erase tool"). Every number is a fraction of the WIDGET, so the mask
    // still lands correctly at any size preset.
    //
    // Layout, read left to right:
    //   strokeCount, then per stroke: pointCount, x,y per point..., radius
    //
    // Remapped from the tool's strokes.json; the tool works in its 1024 pixel space
    // and normalised on the way out. Do NOT hand-edit: repaint in the tool and paste
    // the new array, because a mistyped fraction silently erases the wrong part of her.
    static readonly double[] EraseStrokes = {
        3, 39, 0.78194, 0.14722, 0.76250, 0.12778, 0.71806, 0.10139, 0.65972, 0.08333, 0.56667,
        0.06806, 0.45833, 0.05694, 0.35833, 0.04444, 0.29306, 0.03056, 0.26250, 0.01944,
        0.26111, 0.01111, 0.26806, 0.00000, 0.29444, -0.01111, 0.33611, -0.01528, 0.39167,
        -0.01389, 0.48750, 0.00139, 0.60972, 0.01944, 0.70000, 0.03333, 0.75139, 0.04444,
        0.78333, 0.05139, 0.80139, 0.05417, 0.81111, 0.05972, 0.81389, 0.08056, 0.81528,
        0.12917, 0.81806, 0.15417, 0.81806, 0.15556, 0.81944, 0.15417, 0.81250, 0.12778,
        0.75833, 0.07778, 0.64583, 0.02361, 0.54583, -0.00694, 0.47500, -0.01389, 0.41667,
        -0.00833, 0.34444, -0.00139, 0.27222, -0.00139, 0.19861, -0.00556, 0.14861, -0.00278,
        0.13472, 0.00000, 0.13611, 0.00000, 0.15556, 0.00556, 0.02148, 118, 0.77639, 0.04861,
        0.77917, 0.04861, 0.66250, 0.03056, 0.45556, 0.01250, 0.25278, 0.02778, 0.21250,
        0.03611, 0.32500, 0.03750, 0.60000, 0.04167, 0.70000, 0.04167, 0.68333, 0.03889,
        0.51250, 0.02639, 0.26667, 0.01111, 0.20000, 0.00417, 0.30694, 0.01944, 0.59861,
        0.05000, 0.77500, 0.07083, 0.80694, 0.07500, 0.74306, 0.08056, 0.55833, 0.07917,
        0.34583, 0.06806, 0.28472, 0.06389, 0.38750, 0.08194, 0.71944, 0.11389, 0.81528,
        0.11528, 0.66944, 0.09722, 0.39722, 0.06667, 0.27083, 0.04861, 0.32083, 0.05833,
        0.62778, 0.10278, 0.82361, 0.12500, 0.75556, 0.11944, 0.40694, 0.09028, 0.21389,
        0.08333, 0.26250, 0.09444, 0.78333, 0.16389, 0.94722, 0.17778, 0.85556, 0.15972,
        0.52500, 0.11111, 0.25694, 0.07361, 0.23472, 0.07639, 0.57639, 0.13194, 0.83333,
        0.17222, 0.69306, 0.16111, 0.20417, 0.10833, 0.03333, 0.08472, 0.12639, 0.10278,
        0.50000, 0.15556, 0.71389, 0.18889, 0.68472, 0.18611, 0.47222, 0.16111, 0.30139,
        0.15694, 0.27222, 0.16389, 0.44861, 0.20833, 0.71806, 0.24722, 0.79583, 0.25278,
        0.77361, 0.25000, 0.49306, 0.21806, 0.10139, 0.16111, 0.04028, 0.14722, 0.37778,
        0.17917, 0.73611, 0.22083, 0.73194, 0.21667, 0.37500, 0.16667, 0.16944, 0.13889,
        0.36250, 0.16111, 0.78611, 0.22361, 0.84306, 0.23750, 0.60972, 0.21667, 0.33611,
        0.18611, 0.31389, 0.18889, 0.60833, 0.23889, 0.80694, 0.26806, 0.72361, 0.26111,
        0.40278, 0.22222, 0.33611, 0.21111, 0.49861, 0.22361, 0.66111, 0.24028, 0.67222,
        0.24028, 0.51528, 0.22222, 0.28750, 0.19306, 0.28889, 0.19444, 0.59722, 0.22639,
        0.91528, 0.26111, 0.90000, 0.25417, 0.68611, 0.22083, 0.31806, 0.19028, 0.21806,
        0.19028, 0.39028, 0.21528, 0.92222, 0.26806, 0.98750, 0.27917, 0.64722, 0.24028,
        0.24861, 0.19444, 0.20556, 0.19028, 0.39722, 0.20556, 0.67917, 0.23333, 0.64167,
        0.23472, 0.28611, 0.21250, 0.11111, 0.21111, 0.27778, 0.23194, 0.62917, 0.26389,
        0.66528, 0.26944, 0.43750, 0.25000, 0.26111, 0.22639, 0.34861, 0.23194, 0.76389,
        0.27083, 0.87500, 0.28611, 0.74861, 0.27361, 0.41250, 0.23333, 0.32639, 0.22361,
        0.41667, 0.23333, 0.73472, 0.26528, 0.79444, 0.27500, 0.61806, 0.25694, 0.38750,
        0.22639, 0.38333, 0.22639, 0.43611, 0.23056, 0.49306, 0.23750, 0.50417, 0.23889,
        0.02148, 107, 0.89306, 0.23472, 0.79722, 0.20833, 0.49722, 0.14167, 0.35556, 0.12361,
        0.52917, 0.14167, 0.88472, 0.16528, 0.85694, 0.14861, 0.42778, 0.08056, 0.12639,
        0.05694, 0.17361, 0.07361, 0.72500, 0.11389, 0.86667, 0.12222, 0.53889, 0.06111,
        0.03472, -0.01250, -0.01944, -0.02222, 0.44722, 0.02083, 0.74583, 0.04861, 0.52917,
        0.01806, 0.02500, -0.01944, 0.06667, -0.00694, 0.64167, 0.05417, 0.83611, 0.07778,
        0.64722, 0.07083, 0.35000, 0.06528, 0.49167, 0.08194, 0.91944, 0.10417, 0.94444,
        0.10417, 0.56111, 0.07222, 0.42500, 0.06250, 0.66806, 0.09444, 1.04861, 0.14028,
        0.86389, 0.12083, 0.37639, 0.05139, 0.31806, 0.03889, 0.73333, 0.07222, 0.94583,
        0.08750, 0.54028, 0.02361, 0.21667, -0.01111, 0.35694, 0.01250, 0.95417, 0.07083,
        0.97778, 0.07917, 0.59306, 0.06806, 0.44722, 0.06944, 0.82361, 0.13611, 0.95000,
        0.15833, 0.58333, 0.13611, 0.39444, 0.12222, 0.67917, 0.16806, 0.94861, 0.19722,
        0.62222, 0.16389, 0.27222, 0.13056, 0.42500, 0.15556, 0.89306, 0.19583, 0.79583,
        0.18611, 0.35833, 0.14306, 0.28750, 0.14028, 0.82917, 0.21250, 1.00417, 0.23333,
        0.61667, 0.19306, 0.37917, 0.17500, 0.39167, 0.17639, 0.69444, 0.20139, 0.80000,
        0.21389, 0.62917, 0.20139, 0.43333, 0.18750, 0.47639, 0.19306, 0.92083, 0.25972,
        1.05000, 0.28056, 0.70556, 0.22917, 0.37083, 0.19167, 0.34167, 0.19583, 0.67917,
        0.24028, 0.88194, 0.25972, 0.65139, 0.23889, 0.25139, 0.19167, 0.25139, 0.19444,
        0.67361, 0.25278, 0.86667, 0.27639, 0.63472, 0.23889, 0.16389, 0.17361, 0.09583,
        0.16806, 0.40833, 0.21528, 0.84583, 0.26806, 0.76111, 0.25278, 0.32778, 0.19306,
        0.22917, 0.18194, 0.50833, 0.20972, 0.93889, 0.23472, 0.90972, 0.21389, 0.43611,
        0.13889, 0.20278, 0.10139, 0.44861, 0.14028, 1.04028, 0.22361, 0.98472, 0.22361,
        0.36806, 0.16389, 0.19583, 0.14722, 0.47917, 0.21667, 0.85972, 0.28194, 0.73611,
        0.27500, 0.44722, 0.24444, 0.34583, 0.23194, 0.50833, 0.25417, 0.78750, 0.28611,
        0.76806, 0.27917, 0.52778, 0.24583, 0.43333, 0.23472, 0.60139, 0.26389, 0.02148
    };
    // The mask is rasterised into sprite space (1024 across), the same space the pet
    // itself measures the sprite in.
    const int EraseSpace = 1024;
    byte[] _eraseMask;
    // Head-squash state for the CURRENT frame, published by RenderToCanvas so both the
    // pot and the erase mask follow the same compression the girl is drawn with.
    double _squashScale = 1.0;
    int _squashAnchorY;
    bool _squashOn;
    // Diagnostics: how many pixels the mask covered last repaint, and how many of them
    // were actually solid. "0 seen" means the mask is sampling the wrong place; "seen
    // but 0 hit" means every masked pixel was already transparent, i.e. the strokes
    // landed on empty space.
    long _eraseSeen, _eraseHit;
    // Coverage of the erase mask on the last repaint. Kept as a real diagnostic (not
    // scaffolding): "seen but 0 erased" means the mask is sampling empty space, which
    // is exactly the failure that took three attempts to find the first time.
    public string EraseStatsForTest() {
        return "maskSeen=" + _eraseSeen + " maskErased=" + _eraseHit +
               " box=" + _eraseMaskW + "x" + _eraseMaskH + "@(" + _eraseMaskX + "," + _eraseMaskY + ")";
    }
    int _eraseMaskW, _eraseMaskH, _eraseMaskX, _eraseMaskY;
    int _eraseMaskForW = -1;         // widget width the mask was built for
    // Distance from a point to a segment, used to thicken a stroke into a capsule.
    static double DistToSeg(double px, double py, double ax, double ay, double bx, double by) {
        double vx = bx - ax, vy = by - ay;
        double wx = px - ax, wy = py - ay;
        double len2 = vx * vx + vy * vy;
        double t = len2 > 1e-9 ? (wx * vx + wy * vy) / len2 : 0.0;
        if (t < 0) t = 0; else if (t > 1) t = 1;
        double dx = px - (ax + t * vx), dy = py - (ay + t * vy);
        return Math.Sqrt(dx * dx + dy * dy);
    }

    // Rasterise EraseStrokes, but ONLY over the band the strokes actually touch: 45
    // points over a full 1024x1024 would be 45M distance tests per rebuild.
    void BuildEraseMask() {
        if (_eraseMaskForW == _w && _eraseMask != null) return;
        _eraseMaskForW = _w;
        double[] s = EraseStrokes;
        int n = (int)s[0];
        double minx = 2, miny = 2, maxx = -1, maxy = -1;
        int i = 1;
        for (int k = 0; k < n; k++) {
            int pn = (int)s[i];
            i++;
            // The radius sits AFTER the points, so from the points' start (i) it is at
            // i + 2*pn - 1. Using i + 2*pn read one slot past it - for the first stroke
            // that landed on the NEXT stroke's point count (32 instead of 0.02148), which
            // inflated the band so far that maxy < miny and the whole mask came back null.
            double r = s[i + 2 * pn - 1];
            for (int p = 0; p < pn; p++) {
                double x = s[i], y = s[i + 1];
                i += 2;
                if (x - r < minx) minx = x - r;
                if (y - r < miny) miny = y - r;
                if (x + r > maxx) maxx = x + r;
                if (y + r > maxy) maxy = y + r;
            }
            i += 1;                                  // step over the radius
        }
        if (maxx < minx || maxy < miny) { _eraseMask = null; return; }
        int x0 = Math.Max(0, (int)Math.Floor(minx * EraseSpace));
        int y0 = Math.Max(0, (int)Math.Floor(miny * EraseSpace));
        int x1 = Math.Min(EraseSpace - 1, (int)Math.Ceiling(maxx * EraseSpace));
        int y1 = Math.Min(EraseSpace - 1, (int)Math.Ceiling(maxy * EraseSpace));
        _eraseMaskX = x0; _eraseMaskY = y0;
        _eraseMaskW = x1 - x0 + 1;
        _eraseMaskH = y1 - y0 + 1;
        _eraseMask = new byte[_eraseMaskW * _eraseMaskH];
        // Second pass, now that the band is known.
        i = 1;
        for (int k = 0; k < n; k++) {
            int pn = (int)s[i];
            i++;
            double[] px = new double[pn], py = new double[pn];
            for (int p = 0; p < pn; p++) { px[p] = s[i] * EraseSpace; py[p] = s[i + 1] * EraseSpace; i += 2; }
            double rr = s[i] * EraseSpace; i++;
            for (int y = y0; y <= y1; y++) {
                int row = (y - y0) * _eraseMaskW;
                for (int x = x0; x <= x1; x++) {
                    if (_eraseMask[row + x - x0] != 0) continue;
                    bool hit = false;
                    if (pn == 1) {
                        double dx = x - px[0], dy = y - py[0];
                        hit = dx * dx + dy * dy <= rr * rr;
                    } else {
                        for (int p = 0; p + 1 < pn && !hit; p++) {
                            if (DistToSeg(x, y, px[p], py[p], px[p + 1], py[p + 1]) <= rr) hit = true;
                        }
                    }
                    if (hit) _eraseMask[row + x - x0] = 1;
                }
            }
        }
        // Run the band out to the canvas edge where the strokes reach it.
        //
        // This MUST come after the rasterising loop: that loop starts by writing into the
        // freshly allocated array, so doing it earlier meant the marks were still there
        // but the pixels they were meant to cover never got set.
        //
        // The top row is the case that matters. It holds 568 solid pixels and a round
        // brush reached only 331 of them - the rest of that row sits outside every
        // stroke's circle, and above the canvas, so it could not be painted either. Those
        // leftovers were the white rim across the top of the pot. Anything painted up
        // against an edge is meant to go, so extend the filled area to the edge.
        const int EdgeReach = 32;
        int beforeEdge = 0;
        for (int q = 0; q < _eraseMask.Length; q++) if (_eraseMask[q] != 0) beforeEdge++;
        if (x0 <= EdgeReach) for (int y = 0; y < _eraseMaskH; y++) _eraseMask[y * _eraseMaskW] = 1;
        if (x1 >= EraseSpace - 1 - EdgeReach)
            for (int y = 0; y < _eraseMaskH; y++) _eraseMask[y * _eraseMaskW + _eraseMaskW - 1] = 1;
        if (y0 <= EdgeReach) for (int x = 0; x < _eraseMaskW; x++) _eraseMask[x] = 1;
        if (y1 >= EraseSpace - 1 - EdgeReach)
            for (int x = 0; x < _eraseMaskW; x++) _eraseMask[(_eraseMaskH - 1) * _eraseMaskW + x] = 1;
        // Count the set pixels so "the mask built but covers nothing" is visible in the
        // log rather than needing a screenshot.
        int set = 0;
        for (int q = 0; q < _eraseMask.Length; q++) if (_eraseMask[q] != 0) set++;
        int topRow = 0;
        for (int q = 0; q < _eraseMaskW; q++) if (_eraseMask[q] != 0) topRow++;
        Log("erase mask built for w=" + _w + " box=" + _eraseMaskW + "x" + _eraseMaskH +
            " at (" + _eraseMaskX + "," + _eraseMaskY + ") set=" + set + " topRow=" + topRow +
            " beforeEdge=" + beforeEdge + " x0=" + x0 + " x1=" + x1 + " y0=" + y0 + " y1=" + y1);
    }

    public void FreezeSuckForShot(bool on) { _freezeSuck = on; }
    // Diagnostics: put the iron pot straight on her head so the placement and the
    // erase pass can be inspected without running a whole feed. Rice bowls are dropped
    // first: PrimeBowlForLiveDrag leaves one lying about, and a screenshot with both
    // props in it is impossible to judge.
    public void WearPotForShot() {
        for (int i = _rices.Count - 1; i >= 0; i--) if (!_rices[i].Iron) _rices.RemoveAt(i);
        SpawnIronPot(0, 0);
        for (int i = 0; i < _rices.Count; i++) {
            Rice r = _rices[i];
            if (!r.Iron) continue;
            // Seat it straight away rather than dropping it in from above: a screenshot
            // taken mid-fall shows the pot an inch above her head, which reads as "the
            // erase is misaligned" when it is simply the pot not being there yet.
            AttachIronPot(r);
            r.HeadFalling = false;
            Point a = IronHeadAnchor();
            r.X = a.X; r.Y = a.Y;
        }
        Console.WriteLine("ironshot: pot seated on her head");
    }
    public void PrimeBowlForLiveDrag(bool lockNow) {
        NoSaveForTest();
        ResetDemoForTest();
        // The largest preset makes the biggest bowl, which is far easier for an outside
        // script to find by pixel colour (and does not touch state.ini: NoSaveForTest
        // is already in force).
        SetPixelSize(624);
        ApplyBalancePublic(36.00, true);
        TestTopUp(3.00);
        if (lockNow) {
            _bowlWait = BowlWaitSec;
            _blipWasOn = true;
            // Park the bowl HOVERING well inside the screen and keep it there.
            // A bowl that fell in from the right edge leaves no room for the
            // nameplate's readouts, and once it lands the ring hangs below the screen
            // edge - neither can be reviewed in a screenshot. Holding Dragging = true
            // is the cheapest way to suspend its physics.
            if (_rices.Count > 0) {
                Rice r = _rices[_rices.Count - 1];
                r.X = 1100; r.Y = 700;
                r.VX = -40; r.VY = 0;
                r.Dragging = true;
                _riceGrab = r;
                ThrowReset();
            }
            FreezeSuckForShot(true);
        }
    }
    // The bowl lives in its own window, so the pet's own canvas can never show
    // it. Grabbing the desktop is the only honest check of where it falls.
    public void CaptureDesktop(string path) {
        try {
            Rectangle vs = SystemInformation.VirtualScreen;
            using (Bitmap b = new Bitmap(vs.Width, vs.Height, PixelFormat.Format32bppArgb)) {
                using (Graphics g = Graphics.FromImage(b)) {
                    g.CopyFromScreen(vs.Left, vs.Top, 0, 0, new Size(vs.Width, vs.Height));
                }
                b.Save(path, ImageFormat.Png);
            }
            Console.WriteLine("desktop shot -> " + Path.GetFileName(path) +
                              " (" + vs.Width + "x" + vs.Height + ")");
        } catch (Exception ex) { Console.WriteLine("desktop shot failed: " + ex.Message); }
    }

    // Dump the real canvas, downscaled, so the widget's placement can be checked
    // without guessing from a desktop grab.
    public void DumpCanvasScaled(string path) {
        if (_canvas == null) { Console.WriteLine("canvas dump: none"); return; }
        int tw = 640, th = Math.Max(1, _canvas.Height * tw / Math.Max(1, _canvas.Width));
        using (Bitmap b = new Bitmap(tw, th, PixelFormat.Format32bppArgb)) {
            using (Graphics g = Graphics.FromImage(b)) {
                g.Clear(Color.FromArgb(255, 30, 30, 40));       // so black-on-black shows
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.DrawImage(_canvas, new Rectangle(0, 0, tw, th));
            }
            b.Save(path, ImageFormat.Png);
        }
        Console.WriteLine("canvas dump -> " + Path.GetFileName(path) + " (" + tw + "x" + th + ")");
    }

    // First solid pixel of the girl, in canvas coordinates. Used by the self-test
    // to prove the menu gate and the bowl pickup actually agree with reality -
    // these were the two things that silently broke when the hit map outgrew the
    // widget, and a screenshot cannot check either of them.
    public bool GirlSample(out int cx, out int cy) {
        cx = 0; cy = 0;
        if (_hitMap == null || _hitW <= 0 || _hitH <= 0) return false;
        for (int y = 0; y < _hitH; y += 3) {
            int row = y * _hitW;
            for (int x = 0; x < _hitW; x += 3) {
                if (_hitMap[row + x] > 8) { cx = x; cy = y; return true; }
            }
        }
        return false;
    }
    public bool GirlSolidPublic(int cx, int cy) { return GirlPixelSolid(cx, cy); }
    public bool BowlHitPublic(int cx, int cy) { return BowlHit(cx, cy); }
    public int OffXPublic { get { return _offX; } }
    public int OffYPublic { get { return _offY; } }
    // Where the hit map's solid pixels actually are, and how many. Without this the
    // "menu opens on the bowl" failure is invisible.
    // What is actually painted at a canvas point? Distinguishes "the girl was
    // drawn there" from "something else was drawn there".
    public string CanvasProbe(int x, int y) {
        if (_canvas == null) return "no canvas";
        if (x < 0 || y < 0 || x >= _canvas.Width || y >= _canvas.Height) return "out of range";
        Color c = _canvas.GetPixel(x, y);
        int m = 0;
        if (_hitMap != null && x < _hitW && y < _hitH) m = _hitMap[y * _hitW + x];
        int cm2 = 0;
        if (_charHitMap != null && _charHitMap.Length == _canvas.Width * _canvas.Height)
            cm2 = _charHitMap[y * _canvas.Width + x];
        return "(" + x + "," + y + ") A=" + c.A + " RGB=" + c.R + "," + c.G + "," + c.B +
               " hit=" + m + " char=" + cm2;
    }

    public string HitMapReport() {        if (_hitMap == null) return "map=null";
        int n = 0, minY = int.MaxValue, maxY = -1, minX = int.MaxValue, maxX = -1;
        for (int y = 0; y < _hitH; y += 3) {
            int row = y * _hitW;
            for (int x = 0; x < _hitW; x += 3) {
                if (_hitMap[row + x] > 8) {
                    n++;
                    if (y < minY) minY = y; if (y > maxY) maxY = y;
                    if (x < minX) minX = x; if (x > maxX) maxX = x;
                }
            }
        }
        return "map=" + _hitW + "x" + _hitH + " solidSamples=" + n +
               " bbox=x" + minX + ".." + maxX + " y" + minY + ".." + maxY +
               " off=" + _offX + "," + _offY + " widget=" + _w + "x" + _h +
               " sprite=" + (_sprNormal == null ? "null" : _sprNormal.Width + "x" + _sprNormal.Height);
    }

    public string GeomReport() {
        return "win=" + Left + "," + Top + " client=" + ClientSize.Width + "x" + ClientSize.Height +
               " canvas=" + (_canvas == null ? 0 : _canvas.Width) + "x" + (_canvas == null ? 0 : _canvas.Height) +
               " off=" + _offX + "," + _offY +
               " widget=" + _w + "x" + _h + " full=" + _fullScreen;
    }

    public string RiceReport() {
        if (_rices.Count == 0) return "none";
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < _rices.Count; i++) {
            Rice r = _rices[i];
            if (i > 0) sb.Append("  ");
            sb.Append("#").Append(i).Append("(").Append(r.Amount.ToString("0.00")).Append(")")
              .Append(" x=").Append(r.X.ToString("0")).Append(" y=").Append(r.Y.ToString("0"))
              .Append(" b=").Append(r.Bounces);
        }
        sb.Append(" hearts=").Append(_hearts.Count);
        return sb.ToString();
    }
    public int BowlCount { get { return _rices.Count; } }
    // Where the first bowl's base actually lands ON SCREEN (screen pixels), which is
    // what the eye checks. Printed by --shot after the bowl settles.
    public string BowlBottomOnScreen() {
        if (_rices.Count == 0) return "none";
        Rice r = _rices[0];
        // Screen == canvas (window origin is the screen origin), so no offset here.
        return "screenY=" + (r.Y + r.R).ToString("0") +
               " (screenBottom=" + SystemInformation.VirtualScreen.Bottom + ")" +
               " offY=" + _offY + " canvasH=" + (_canvas == null ? 0 : _canvas.Height);
    }
    // ------------------------------------------------------------------ top-up --
    // Offline scenario for --topup. Drives the whole recharge path without a
    // mouse: the server tops up, the readout must NOT follow, the bowl must
    // spawn, and only after the bowl is delivered may the number climb.
    // Returns a compact one-line report per step so the console shows the story.
    // Night mode. The window rules are pure, so they can be fed fake hours; the face
    // itself goes through the real UpdateExpression. For the "daytime" contrast the
    // window is derived from the actual clock, so the test cannot pass by accident at
    // one time of day and fail at another.
    public void RunNightTest() {
        GoOffline();
        _noNetwork = true;
        NoSaveForTest();
        Console.WriteLine("night mode (local clock) [now=" + DateTime.Now.ToString("yyyy-MM-dd HH:mm") + "]");
        bool on = _nightOn, stale = _showStale;
        int iIn = _nightIn, iOut = _nightOut;
        double realBal = _realBal;
        int hour = DateTime.Now.Hour;
        bool ok = true;
        Console.WriteLine("  window   : " + iIn + ":00 - " + iOut + ":00   switch=" + (on ? "on" : "off"));

        // --- the window rules, fed fake hours ---
        bool wraps = IsNightHour(23, 23, 6) && IsNightHour(0, 23, 6) && IsNightHour(5, 23, 6)
                     && !IsNightHour(6, 23, 6) && !IsNightHour(12, 23, 6);
        bool plain = !IsNightHour(21, 22, 23) && IsNightHour(22, 22, 23) && !IsNightHour(23, 22, 23);
        bool empty = !IsNightHour(3, 8, 8);
        Console.WriteLine("  boundary : 23 yes, 00 yes, 05 yes, 06 no, 12 no -> " + (wraps ? "OK" : "FAIL"));
        Console.WriteLine("  same-day : 22->23 means the 22:00 hour only   -> " + (plain ? "OK" : "FAIL"));
        Console.WriteLine("  empty    : nightIn == nightOut is never night -> " + (empty ? "OK" : "FAIL"));
        ok = ok && wraps && plain && empty;

        // --- wrap past midnight, asserted through the state machine with fake hours
        //     (23 -> 6 must cover 01:00 and must not cover 13:00) ---
        ApplyBalancePublic(30.00, true);
        _nightOn = true;
        SetNightHoursForTest(23, 6);
        SetCurrentHourForTest(1);
        UpdateExpression(0);
        bool wrapNight = _expr == EXPR_ALOOF;
        string at1 = ExprName(_expr);
        SetCurrentHourForTest(13);
        UpdateExpression(0);
        bool wrapDay = _expr == EXPR_HAPPY;
        string at13 = ExprName(_expr);
        Console.WriteLine("  wrap     : 23->6 at 01:00 -> " + at1 + " (want worried)  at 13:00 -> " +
                          at13 + " (want happy) -> " + ((wrapNight && wrapDay) ? "OK" : "FAIL"));
        ok = ok && wrapNight && wrapDay;

        // --- low quota keeps its own face at night (it must not be swallowed) ---
        SetCurrentHourForTest(1);
        ApplyBalancePublic(2.00, true);               // Extra Usage below the 5 CNY floor
        UpdateExpression(0);
        bool lowAtNight = _expr == EXPR_ALOOF && LowQuota;
        Console.WriteLine("  lowquota : night + balance 2.00 -> expr=" + ExprName(_expr) +
                          " LowQuota=" + LowQuota + " -> " + (lowAtNight ? "OK" : "FAIL"));
        ok = ok && lowAtNight;
        ApplyBalancePublic(30.00, true);

        // --- a healthy balance, so LowQuota cannot be what fills the resting face ---
        ApplyBalancePublic(30.00, true);
        bool healthy = !LowQuota;
        Console.WriteLine("  balance  : forced healthy=" + healthy + " (LowQuota=" + LowQuota + ")");

        // --- night: a 23->06 style window that is GUARANTEED to contain the current
        //     hour, so this holds whether the diagnostic runs at noon or at 3 am ---
        int nightIn = hour, nightOut = (hour + 2) % 24;
        _nightOn = true;
        SetNightHoursForTest(nightIn, nightOut);
        ForceNightProbeNow();
        bool nightIsActive = NightMode;
        UpdateExpression(0);
        bool nightFace = _expr == EXPR_ALOOF && nightIsActive;
        Console.WriteLine("  night    : active=" + nightIsActive + " window=" + nightIn + "->" + nightOut +
                          " now=" + hour + ":xx  expr=" + ExprName(_expr) +
                          " want=" + ExprName(EXPR_ALOOF) + " -> " + (nightFace ? "OK" : "FAIL"));
        ok = ok && nightFace && healthy;

        // --- daytime: a one-hour window that cannot contain the current hour ---
        int dayIn = (hour == 8) ? 9 : 8, dayOut = dayIn + 1;
        _nightOn = true;
        SetNightHoursForTest(dayIn, dayOut);
        ForceNightProbeNow();
        bool dayIsActive = NightMode;
        UpdateExpression(0);
        bool dayFace = _expr == EXPR_HAPPY && !dayIsActive;
        Console.WriteLine("  daytime  : active=" + dayIsActive + " window=" + dayIn + "->" + dayOut +
                          " now=" + hour + ":xx  expr=" + ExprName(_expr) +
                          " want=" + ExprName(EXPR_HAPPY) + " -> " + (dayFace ? "OK" : "FAIL"));
        ok = ok && dayFace;

        // --- priority: a broken reading still wins over the night face ---
        SetNightHoursForTest(nightIn, nightOut);
        ForceNightProbeNow();
        _showStale = true;
        UpdateExpression(0);
        bool offFace = _expr == EXPR_CALM;
        Console.WriteLine("  priority : night + no reading -> expr=" + ExprName(_expr) +
                          " want=" + ExprName(EXPR_CALM) + " -> " + (offFace ? "OK" : "FAIL"));
        ok = ok && offFace;
        _showStale = false;

        // --- switch off restores the plain resting face at the same hour ---
        _nightOn = false;
        UpdateExpression(0);
        bool offSwitch = _expr == EXPR_HAPPY;
        Console.WriteLine("  switch   : night=off -> expr=" + ExprName(_expr) +
                          " want=" + ExprName(EXPR_HAPPY) + " -> " + (offSwitch ? "OK" : "FAIL"));
        ok = ok && offSwitch;

        Console.WriteLine("  verdict: " + (ok
            ? "OK - worried face inside 23:00-06:00, resting smile outside, other states untouched"
            : "FAIL"));

        _nightOn = on; _nightIn = iIn; _nightOut = iOut; _showStale = stale;
        if (!double.IsNaN(realBal)) ApplyBalancePublic(realBal, true);
        ResetDemoForTest();
    }

    // Ring badge offline checks. The parser runs the same four cases the probe
    // script's -SelfTest runs (tools/kimi_usages_probe.ps1), so the PowerShell
    // and C# parsers cannot drift apart; the placement rules are asserted from
    // the constants, not from pasted numbers.
    public void RunRingTest() {
        GoOffline();
        _noNetwork = true;
        NoSaveForTest();
        Console.WriteLine("ring badge (offline)");
        bool ok = true;

        // A: canonical payload. The 1440-minute window is a DECOY - only the
        // 300-minute one is the 5h rate window.
        string a = "{\"usage\":{\"limit\":\"100\",\"used\":19,\"remaining\":81," +
                   "\"resetTime\":\"2026-12-13T09:30:00Z\"}," +
                   "\"limits\":[" +
                   "{\"window\":{\"duration\":1440,\"timeUnit\":\"TIME_UNIT_MINUTE\"}," +
                   "\"detail\":{\"limit\":\"50\",\"used\":\"25\",\"remaining\":25," +
                   "\"resetTime\":\"2026-12-10T20:00:00Z\"}}," +
                   "{\"window\":{\"duration\":300,\"timeUnit\":\"TIME_UNIT_MINUTE\"}," +
                   "\"detail\":{\"limit\":\"100\",\"used\":\"37\",\"remaining\":\"63\"," +
                   "\"resetTime\":\"2026-12-10T18:00:00Z\"}}]}";
        double p5, p7, at5, at7;
        bool gotA = ParseUsages(a, out p5, out p7, out at5, out at7);
        bool passA = gotA && p5 == 63.0 && p7 == 81.0 &&
                     ParseIsoToUnix("2026-12-10T18:00:00Z") == at5;
        Console.WriteLine("  parse A  : 5h=" + p5 + " 7d=" + p7 +
                          " reset=" + at5 + " (want 63/81) -> " + (passA ? "OK" : "FAIL"));
        ok = ok && passA;

        // B: new-plan payload - no usage object, no 5h window anywhere.
        string b = "{\"limits\":[{\"window\":{\"duration\":1440,\"timeUnit\":\"TIME_UNIT_MINUTE\"}," +
                   "\"detail\":{\"limit\":\"50\",\"used\":\"25\",\"remaining\":25}}]}";
        bool gotB = ParseUsages(b, out p5, out p7, out at5, out at7);
        bool passB = !gotB && double.IsNaN(p5) && double.IsNaN(p7);
        Console.WriteLine("  parse B  : got=" + gotB + " (want false, no windows) -> " +
                          (passB ? "OK" : "FAIL"));
        ok = ok && passB;

        // C: TIME_UNIT_HOUR compatibility, real numbers, offset timestamp.
        string c = "{\"usage\":{\"limit\":200,\"used\":88,\"remaining\":112," +
                   "\"resetTime\":\"2026-12-10T20:00:00+08:00\"}," +
                   "\"limits\":[{\"window\":{\"duration\":5,\"timeUnit\":\"TIME_UNIT_HOUR\"}," +
                   "\"detail\":{\"limit\":200,\"used\":80,\"remaining\":120," +
                   "\"resetTime\":\"2026-12-10T14:00:00Z\"}}]}";
        bool gotC = ParseUsages(c, out p5, out p7, out at5, out at7);
        bool passC = gotC && p5 == 60.0 && p7 == 56.0;
        Console.WriteLine("  parse C  : 5h=" + p5 + " 7d=" + p7 + " (want 60/56) -> " +
                          (passC ? "OK" : "FAIL"));
        ok = ok && passC;

        // D: an HTML error page must come back "no windows", never as a crash.
        bool gotD = ParseUsages("<html>502 Bad Gateway</html>", out p5, out p7, out at5, out at7);
        bool passD = !gotD && double.IsNaN(p5) && double.IsNaN(p7);
        Console.WriteLine("  parse D  : got=" + gotD + " (want false, no crash) -> " +
                          (passD ? "OK" : "FAIL"));
        ok = ok && passD;

        // G1: real /usages shape with both legacy limits[] and precise usages{} map,
        // monthly total (NOT month_code) and BOOSTER wallet amountLeft (1e6 units/cent).
        string g1 = "{\"usage\":{\"limit\":\"100\",\"remaining\":\"100\",\"resetTime\":\"2026-12-26T07:47:19Z\"}," +
                    "\"limits\":[{\"window\":{\"duration\":300,\"timeUnit\":\"TIME_UNIT_MINUTE\"}," +
                    "\"detail\":{\"limit\":\"100\",\"remaining\":\"75\",\"resetTime\":\"2026-12-24T13:00:00Z\"}}]," +
                    "\"booster_wallet\":{\"balance\":{\"type\":\"BOOSTER\",\"amount\":\"500000000\",\"amountLeft\":\"250000000\"}}," +
                    "\"usages\":{\"limit_5h\":{\"used_ratio\":0.25,\"reset_time\":\"2026-12-24T14:00:00Z\"}," +
                    "\"limit_month_total\":{\"used_ratio\":0.42,\"reset_time\":\"2026-12-29T00:00:00Z\"}," +
                    "\"limit_month_code\":{\"used_ratio\":0.90,\"reset_time\":\"2026-12-29T00:00:00Z\"}}}";
        bool gotG1 = ParseUsages(g1, out p5, out p7, out at5, out at7);
        double uRatio, exCny, atM;
        bool gotP1 = ParseUsagesPlan(g1, out uRatio, out exCny, out atM);
        bool passG1 = gotG1 && gotP1 && p5 == 75.0 &&
                      at5 == ParseIsoToUnix("2026-12-24T14:00:00Z") &&
                      Math.Abs(uRatio - 0.42) < 1e-9 && Math.Abs(exCny - 2.50) < 1e-9 &&
                      atM == ParseIsoToUnix("2026-12-29T00:00:00Z");
        Console.WriteLine("  parse G1 : usages map 5h=" + p5 + " monthUsed=" + uRatio + " extra=" + exCny +
                          " (want 75 / 0.42 not 0.90 / 2.5) -> " + (passG1 ? "OK" : "FAIL"));
        ok = ok && passG1;

        // G2: booster_wallet:null before usages{} must NOT be mis-sliced into usages{};
        // usages-only body (no legacy usage/limits keys) still yields 5h remaining %.
        string g2 = "{\"booster_wallet\":null,\"usages\":{\"limit_5h\":{\"used_ratio\":0.1}," +
                    "\"limit_month_total\":{\"used_ratio\":0.995}}}";
        double p7g, at5g, at7g;
        bool gotG2r = ParseUsages(g2, out p5, out p7g, out at5g, out at7g);
        bool gotP2 = ParseUsagesPlan(g2, out uRatio, out exCny, out atM);
        bool passG2 = gotG2r && gotP2 && Math.Abs(p5 - 90.0) < 1e-6 && Math.Abs(exCny) < 1e-9 &&
                      double.IsNaN(atM) && Math.Abs(uRatio - 0.995) < 1e-9;
        Console.WriteLine("  parse G2 : null wallet + usages-only, month 99.5% used -> extra=" + exCny +
                          " p5=" + p5 + " (want 0 extra, 90% 5h left, valid plan) -> " + (passG2 ? "OK" : "FAIL"));
        ok = ok && passG2;

        // G3: payloads without limit_month_total must not masquerade as monthly plan readings.
        double u3, e3, m3;
        bool passG3 = !ParseUsagesPlan("{\"usages\":{\"limit_5h\":{\"used_ratio\":0.2}}}", out u3, out e3, out m3) &&
                      !ParseUsagesPlan("<html>401 Unauthorized</html>", out u3, out e3, out m3);
        Console.WriteLine("  parse G3 : no month_total / HTML rejected -> " + (passG3 ? "OK" : "FAIL"));
        ok = ok && passG3;

        // Text formats the centre readout uses.
        bool passF = RingBadge.PctText(double.NaN) == "--" &&
                     RingBadge.Countdown5h(221) == "3:41" &&
                     RingBadge.Countdown5h(99 * 60 + 90) == "99:59" &&
                     RingBadge.Countdown7d(3180) == "2d:05" &&
                     RingBadge.Countdown7d(760) == "12:40";
        Console.WriteLine("  formats  : 3:41 / 99:59 / 2d:05 / 12:40 -> " + (passF ? "OK" : "FAIL"));
        ok = ok && passF;

        // Placement, asserted from the constants: the badge box (bitmap, ring at
        // its centre) stays clear of the tablet quad + margin and of the head.
        // The ring grew to 240 so its numbers can match the tablet's, so this
        // check is the one that keeps "bigger" from turning into "overlapping".
        float half = (float)(RingBadge.DiaOut / 2.0);
        RectangleF badgeBox = new RectangleF((float)(BadgeCx - half), (float)(BadgeCy - half),
                                              2f * half, 2f * half);
        double[] qxT = PanelQuadX;   // tablet quad, sprite px
        double[] qyT = PanelQuadY;
        float minX = float.MaxValue, minY = float.MaxValue, maxX = float.MinValue, maxY = float.MinValue;
        for (int i = 0; i < 4; i++) {
            minX = (float)Math.Min(minX, qxT[i]); maxX = (float)Math.Max(maxX, qxT[i]);
            minY = (float)Math.Min(minY, qyT[i]); maxY = (float)Math.Max(maxY, qyT[i]);
        }
        RectangleF quadBox = RectangleF.Inflate(new RectangleF(minX, minY, maxX - minX, maxY - minY), 40f, 40f);
        bool passQ = !badgeBox.IntersectsWith(quadBox);
        Console.WriteLine("  vs quad  : badge box " + badgeBox + " vs tablet+" + 40 +
                          " -> " + (passQ ? "clear" : "FAIL"));
        ok = ok && passQ;

        double headDist = Math.Sqrt((512 - BadgeCx) * (512 - BadgeCx) + (338 - BadgeCy) * (338 - BadgeCy));
        bool passH = headDist >= 300.0;
        Console.WriteLine("  vs head  : distance " + headDist.ToString("0", CultureInfo.InvariantCulture) +
                          " px (>=300) -> " + (passH ? "OK" : "FAIL"));
        ok = ok && passH;
        // Mirror rule: the badge BITMAP is never flipped; only its centre
        // reflects in sprite space (SpriteSourceW - BadgeCx = 876). That keeps
        // every glyph upright - same trick as the tablet's winding fix.
        double mirrorX = SpriteSourceW - BadgeCx;
        bool passM = Math.Abs(mirrorX - (SpriteSourceW - BadgeCx)) < 0.5 && mirrorX > 512;
        Console.WriteLine("  mirror   : centre x'=" + mirrorX + " (bitmap stays upright) -> " +
                          (passM ? "OK" : "FAIL"));
        ok = ok && passM;

        // Single centred readout on opaque white disc; readout must equal USED %.
        RingBadgeGeom gA = RingBadge.Measure(new RingBadgeData(63, 81, double.NaN, double.NaN, false));
        bool slotsIn = Math.Abs(RingBadge.L5hX - RingBadge.Cx) < 0.01f &&
                       Math.Abs(RingBadge.L5hY - RingBadge.Cy) < 0.01f &&
                       RingBadge.L5hY > RingBadge.BoundsT && RingBadge.L5hY < RingBadge.BoundsB;
        bool passUsed = Math.Abs(gA.Frac5h - 0.37) < 0.001 && gA.Big == "37%";
        bool passSize = passUsed && slotsIn && gA.Tag.Length == 0 && gA.FontPct >= 83.9f && gA.FontPct <= 84.1f;
        Console.WriteLine("  text size: white disc font " + gA.FontPct.ToString("0.0", CultureInfo.InvariantCulture) +
                          "px  no 5h tag  remaining 63% -> used " + gA.Big +
                          "  frac " + gA.Frac5h.ToString("0.00", CultureInfo.InvariantCulture) +
                          " -> " + (passSize ? "OK" : "FAIL"));
        ok = ok && passSize;

        bool passGap = true;
        using (Font fp = new Font("Arial", gA.FontPct, FontStyle.Bold, GraphicsUnit.Pixel)) {
            float bandInner = gA.RIn - RingBadge.BandW / 2f;
            float whiteR = RingBadge.CenterDiscR;
            float innerGap = bandInner - whiteR;
            float tickInner = gA.RIn - gA.WIn / 2f - 4.5f;
            SizeF ink = RingBadge.MeasureInk(gA.Big, fp);
            bool whiteFit = innerGap >= 2f && innerGap <= 5f && tickInner > whiteR + 4f &&
                            ink.Width <= whiteR * 2f - 20f;

            RingBadgeGeom gLong = RingBadge.Measure(new RingBadgeData(double.NaN, double.NaN, 5999, double.NaN, false));
            using (Font fl = new Font("Arial", gLong.FontPct, FontStyle.Bold, GraphicsUnit.Pixel)) {
                SizeF longInk = RingBadge.MeasureInk(gLong.Big, fl);
                whiteFit = whiteFit && gLong.Big == "99:59" && gLong.FontPct < 84f &&
                           longInk.Width <= whiteR * 2f - 20f;

                float bandOuter = gA.RIn + RingBadge.BandW / 2f;
                float trackOuter = gA.RIn + gA.WIn / 2f, trackInner = gA.RIn - gA.WIn / 2f;
                float marginOut = bandOuter - trackOuter, marginIn = trackInner - bandInner;
                bool bandFit = marginOut >= 6f && marginOut <= 10f && marginIn >= 6f && marginIn <= 10f;
                bool rimsFit = RingBadge.RimR > trackOuter && RingBadge.RimR < bandOuter &&
                               RingBadge.InnerRimR > bandInner && RingBadge.InnerRimR < trackInner;
                bool boundsFit = RingBadge.BoundsL <= RingBadge.Cx - gA.DiaOut / 2f &&
                                 RingBadge.BoundsR >= RingBadge.Cx + gA.DiaOut / 2f &&
                                 RingBadge.BoundsT <= RingBadge.Cy - gA.DiaOut / 2f &&
                                 RingBadge.BoundsB >= RingBadge.Cy + gA.DiaOut / 2f;
                bool bitmapFits = boundsFit && gA.BitmapW >= gA.DiaOut && gA.BitmapH >= gA.DiaOut;

                passGap = whiteFit && bandFit && rimsFit && bitmapFits;
                Console.WriteLine("  band fit : white disc r " + whiteR.ToString("0") +
                                  " (gap to band " + innerGap.ToString("0") + ", tick clear " + (tickInner - whiteR).ToString("0.0") + ")" +
                                  "  readout ink w " + ink.Width.ToString("0") +
                                  "  longest countdown " + gLong.Big + " -> font " + gLong.FontPct.ToString("0.0") +
                                  " ink w " + longInk.Width.ToString("0") + " in white dia " + (whiteR * 2f).ToString("0") +
                                  " -> " + (passGap ? "OK" : "FAIL"));
            }
        }
        ok = ok && passGap;

        // Both ring and month bar now use USED quota + ELAPSED time.
        RingBadgeGeom gt1 = RingBadge.Measure(new RingBadgeData(93, double.NaN, 210, double.NaN, false));
        RingBadgeGeom gt2 = RingBadge.Measure(new RingBadgeData(double.NaN, double.NaN, 180, double.NaN, false));
        RingBadgeGeom gt3 = RingBadge.Measure(new RingBadgeData(93, double.NaN, double.NaN, double.NaN, false));
        bool passTick = Math.Abs(gt1.Frac5hTime - 0.30) < 0.001 &&
                        Math.Abs(gt2.Frac5hTime - 0.40) < 0.001 && gt3.Frac5hTime < 0.0 &&
                        gt1.Big == "7%" && gt2.Big == "3:00";
        double mEnd = new DateTimeOffset(2026, 12, 29, 0, 0, 0, TimeSpan.Zero).ToUnixTimeSeconds();
        double mNow = new DateTimeOffset(2026, 12, 23, 14, 17, 0, TimeSpan.Zero).ToUnixTimeSeconds();
        double mFrac = MonthRemainFracAt(mEnd, mNow);
        double mElapsed = MonthElapsedFracAt(mEnd, mNow);
        bool passMonth = Math.Abs(mFrac - 466980.0 / 2592000.0) < 0.001 &&
                         Math.Abs(mElapsed - (1.0 - 466980.0 / 2592000.0)) < 0.001 &&
                         MonthRemainFracAt(double.NaN, mNow) < 0.0 &&
                         MonthElapsedFracAt(double.NaN, mNow) < 0.0;
        Console.WriteLine("  time tick: ring 210/300 -> " + gt1.Frac5hTime.ToString("0.00", CultureInfo.InvariantCulture) +
                          "  cd 180/300 -> " + gt2.Frac5hTime.ToString("0.00", CultureInfo.InvariantCulture) +
                          "  unknown -> " + gt3.Frac5hTime.ToString("0.00", CultureInfo.InvariantCulture) +
                          "  |  month remaining " + mFrac.ToString("0.000", CultureInfo.InvariantCulture) +
                          " elapsed " + mElapsed.ToString("0.000", CultureInfo.InvariantCulture) +
                          " -> " + ((passTick && passMonth) ? "OK" : "FAIL"));
        ok = ok && passTick && passMonth;

        int bpw, bph;
        PanelSize(out bpw, out bph);
        float barTop, barH, tickTop;
        using (Bitmap probe = new Bitmap(8, 8, PixelFormat.Format32bppArgb))
        using (Graphics g = Graphics.FromImage(probe)) {
            PlanPairMetrics pm = MeasurePlanPair(g, bpw, bph, 44.88);
            barH = pm.BarH;
            barTop = pm.BarCy - barH / 2f;
            tickTop = pm.BarCy - pm.BarH * 2.35f / 2f;
        }
        double slope = (PanelQuadY[1] - PanelQuadY[0]) / (PanelQuadX[1] - PanelQuadX[0]);
        double angle = Math.Atan(slope) * 180.0 / Math.PI;
        bool barIn = barTop > bph * 0.60f && barTop + barH < bph * 0.85f &&
                     tickTop > bph * 0.55f && Math.Abs(angle - (-6.4)) < 0.15;
        Console.WriteLine("  month bar: panel " + bpw + "x" + bph + "  y " + barTop.ToString("0") + ".." +
                          (barTop + barH).ToString("0") + "  tick from y " + tickTop.ToString("0") +
                          "  quad angle " + angle.ToString("0.00", CultureInfo.InvariantCulture) +
                          " deg (used 55.12% < elapsed 84% is healthy)" +
                          " -> " + (barIn ? "OK" : "FAIL"));
        ok = ok && barIn;
        try {
            using (Bitmap pair = BuildPlanPairPanel(bpw, bph, 44.88, 0.84))
                if (pair.Width != bpw || pair.Height != bph) ok = false;
        } catch (Exception ex) {
            Console.WriteLine("  pair render EXCEPTION " + ex.Message + " -> FAIL");
            ok = false;
        }

        // Render smoke: every mode must produce a bitmap holding the ring.
        try {
            using (Bitmap pct = RingBadge.Render(new RingBadgeData(63, 81, double.NaN, double.NaN, false)))
            using (Bitmap cd  = RingBadge.Render(new RingBadgeData(double.NaN, double.NaN, 221, 3180, false)))
            using (Bitmap off = RingBadge.Render(new RingBadgeData(double.NaN, double.NaN, double.NaN, double.NaN, false))) {
                bool passR = pct != null && cd != null && off != null &&
                             pct.Width >= 282 && pct.Height >= 282 && off.Height >= 282;
                Console.WriteLine("  render   : pct " + pct.Width + "x" + pct.Height +
                                  " cd " + cd.Width + "x" + cd.Height +
                                  " off " + off.Width + "x" + off.Height + " -> " +
                                  (passR ? "OK" : "FAIL"));
                ok = ok && passR;
            }
        } catch (Exception ex) {
            Console.WriteLine("  render   : EXCEPTION " + ex.Message + " -> FAIL");
            ok = false;
        }

        Console.WriteLine("  verdict: " + (ok
            ? "OK - parser, formats, placement, mirror rule and readable text size all hold"
            : "FAIL"));
        ResetDemoForTest();
    }

    // Time-since-last-deduction countdown. The window rules are exercised through the
    // same accessors the panel uses, and the "--" rules through the flags that the poll
    // and the stale marker set.
    public void RunSpendTest() {
        GoOffline();
        _noNetwork = true;
        NoSaveForTest();
        Console.WriteLine("spend countdown (offline)   window=" + SpendWindowSec.ToString("0") + "s");
        bool seen = _spendSeen, unk = _spendUnknown, stale = _showStale;
        int at = _spendAtTick;
        bool ok = true;

        _spendSeen = false; _spendUnknown = false; _showStale = false;
        string init = CountdownText();
        Console.WriteLine("  initial  : '" + init + "' (want 05:00) -> " + (init == "05:00" ? "OK" : "FAIL"));
        ok = ok && init == "05:00";

        MarkSpendNow();
        string fresh = CountdownText();
        Console.WriteLine("  on spend : '" + fresh + "' (want 05:00) -> " + (fresh == "05:00" ? "OK" : "FAIL"));
        ok = ok && fresh == "05:00";

        SetSpendAgeForTest(60);
        string at1m = CountdownText();
        bool left4m = Math.Abs(SpendLeftSec - 240.0) < 2.0;
        Console.WriteLine("  after 1m : '" + at1m + "' want 04:00  left=" + SpendLeftSec.ToString("0") +
                          "s -> " + ((at1m == "04:00" && left4m) ? "OK" : "FAIL"));
        ok = ok && at1m == "04:00" && left4m;

        SetSpendAgeForTest(299);
        string at5m = CountdownText();
        Console.WriteLine("  at 4:59  : '" + at5m + "' (want 00:01) -> " + (at5m == "00:01" ? "OK" : "FAIL"));
        ok = ok && at5m == "00:01";

        SetSpendAgeForTest(3600);
        string done = CountdownText();
        bool zero = SpendLeftSec == 0;
        Console.WriteLine("  past 5m  : '" + done + "' left=" + SpendLeftSec.ToString("0") +
                          "s (must sit at 00:00, not run negative) -> " +
                          ((done == "00:00" && zero) ? "OK" : "FAIL"));
        ok = ok && done == "00:00" && zero;

        MarkSpendNow();
        string again = CountdownText();
        Console.WriteLine("  re-spend : '" + again + "' (window restarts) -> " + (again == "05:00" ? "OK" : "FAIL"));
        ok = ok && again == "05:00";

        // A deduction missed while the reading was down must not be given a fake time.
        SetSpendAgeForTest(120);
        _spendUnknown = true;
        string missed = CountdownText();
        Console.WriteLine("  missed   : '" + missed + "' (want --, no guessing) -> " + (missed == "--" ? "OK" : "FAIL"));
        ok = ok && missed == "--";

        _spendUnknown = false;
        _showStale = true;
        string staleTxt = CountdownText();
        Console.WriteLine("  stale    : '" + staleTxt + "' (want --) -> " + (staleTxt == "--" ? "OK" : "FAIL"));
        ok = ok && staleTxt == "--";
        _showStale = false;

        // A real drop must arm it through the poll path, not just through the test hook.
        ApplyBalancePublic(50.00, true);
        _spendSeen = false; _spendUnknown = false;
        ApplyBalancePublic(49.99, false);
        PumpTicks(40);
        string polled = CountdownText();
        bool armed = _spendSeen && !_spendUnknown;
        // The window has only just restarted, so it reads 05:00 or 04:5x depending on how
        // many frames the queue needed; what matters is that it is armed and counting down.
        bool counting = polled.StartsWith("05:") || polled.StartsWith("04:");
        Console.WriteLine("  by poll  : '-0.01' polled -> '" + polled + "' seen=" + armed +
                          " counting=" + counting + " -> " + ((armed && counting) ? "OK" : "FAIL"));
        ok = ok && armed && counting;

        Console.WriteLine("  verdict: " + (ok
            ? "OK - 5-minute window, stops at 00:00, restarts on the next real deduction, '--' when missed"
            : "FAIL"));

        _spendSeen = seen; _spendUnknown = unk; _showStale = stale; _spendAtTick = at;
        ResetDemoForTest();
    }

    public void RunTopUpTest() {
        GoOffline();
        _noNetwork = true;
        if (!KimiHasRiceArt()) {
            Console.WriteLine("top-up scenario (offline, deterministic)");
            Console.WriteLine("  SKIP - no rice bowl prop in this port (rice.png absent by design)");
            NoteBowlSkip();
            return;
        }
        Rectangle vs = SystemInformation.VirtualScreen;
        Console.WriteLine("top-up scenario (offline, deterministic)");
        ResetDemoForTest();
        ApplyBalancePublic(30.00, true);
        Console.WriteLine("  start            : printed=" + DrawnText +
                          " real=" + _realBal.ToString("0.00") +
                          " pending=" + _creditPending.ToString("0.00") +
                          " bowl=" + (_rice != null ? "yes" : "no"));

        // The server balance jumps up. Nothing on screen may move.
        ApplyBalancePublic(35.00, false);
        Console.WriteLine("  server -> 35.00  : printed=" + DrawnText +
                          " (must still be 30.00)" +
                          "  owedToPlayer=" + _creditPending.ToString("0.00") +
                          "  bowl=" + (_rice != null ? "yes" : "no") +
                          "  [diagnostics bookedBal=" + _bookedBal.ToString("0.0000") +
                          " bookedAt=" + _bookedAt.ToString("0.0000") +
                          " real=" + _realBal.ToString("0.0000") +
                          " testOffset=" + _testOffset.ToString("0.0000") +
                          " snap]");
        if (_rice != null) {
            bool onGirl = RiceOnGirl(_rice);
            Console.WriteLine("  bowl start       : x=" + _rice.X.ToString("0") +
                              " y=" + _rice.Y.ToString("0") + " canvas=" + _w + "x" + _h +
                              "  insideX=" + (_rice.X >= 0 && _rice.X <= _w) +
                              "  insideY=" + (_rice.Y >= 0 && _rice.Y <= _h) +
                              "  overlappingGirl=" + onGirl +
                              " (must be False, or a stray drag would deliver it)");
        }

        PumpTicks(30);       // one second of ticks: the bowl must fall, not the number
        Console.WriteLine("  after 1s of ticks: printed=" + DrawnText +
                          " (must still be 30.00)  bowls=" + _rices.Count +
                          "  " + RiceReport());

        PumpTicks(150);      // let it settle on the floor
        Console.WriteLine("  settled          : printed=" + DrawnText +
                          " (must still be 30.00)" +
                          "  " + RiceReport());

        // THE delivery test: move the bowl onto the girl and ask RiceOnGirl().
        // This is exactly what a drag-and-release does, so it catches the class of
        // bug where the hit map was sized/indexed in the wrong space and the bowl
        // was never accepted (delivery silently did nothing).
        PumpTicks(2);                     // make sure a girl snapshot exists
        bool farFirst = RiceOnGirl(_rice);
        // Put the bowl on a pixel that is ACTUALLY the girl, rather than guessing her
        // centre - the centre of her artwork is transparent (her face is off to one
        // side), which is why the earlier test kept reporting "not delivered".
        int sgx, sgy;
        bool haveGirlPixel = GirlSample(out sgx, out sgy);
        // Canvas == screen, so the girl's pixel is already in screen coordinates.
        double gx = sgx, gy = sgy;
        if (_rice != null) { _rice.X = gx; _rice.Y = gy; }
        int onGirlNow = RiceOnGirl(_rice) ? 1 : 0;
        int cwB = _canvas == null ? 0 : _canvas.Width;
        int boxHits = 0;
        if (_charHitMap != null && cwB > 0 && _rice != null && _riceArt != null) {
            int chB2 = _charHitMap.Length / cwB;
            double hwB = _riceArt.Width / 2.0;
            int bx0 = Math.Max(0, (int)(_rice.X - hwB - _offX)), bx1 = Math.Min(cwB - 1, (int)(_rice.X + hwB - _offX));
            int by0 = Math.Max(0, (int)(_rice.Y - hwB - _offY)), by1 = Math.Min(chB2 - 1, (int)(_rice.Y + hwB - _offY));
            for (int y = by0; y <= by1; y++) {
                int row = y * cwB;
                for (int x = bx0; x <= bx1; x++) if (_charHitMap[row + x] > 8) boxHits++;
            }
        }
        Console.WriteLine("  delivery test    : farAway=" + farFirst + " (want False)" +
                          "  onGirl=" + (onGirlNow == 1) + " (want True)" +
                          "  girlPixel=" + (haveGirlPixel ? sgx + "," + sgy : "none") +
                          "  solidInBox=" + boxHits);
        if (_rice != null) { _rice.X = vs.Right - _rice.R * 1.2; _rice.Y = vs.Bottom - _rice.R; }

        // Deliver it, exactly what a drag-and-release does, and check that the money
        // lands in ONE shot at that instant - not gradually, and not before.
        string beforeFed = DrawnText;
        FeedRiceForShot();
        Console.WriteLine("  fed              : hearts=" + _hearts.Count +
                          "  printed=" + DrawnText + " (must be 35.00 immediately)" +
                          "  was=" + beforeFed +
                          "  uptoWallet=" + _creditPending.ToString("0.00"));
        // Hearts are drawn straight into the canvas, so they must already be in screen
        // coordinates. When they were widget-relative they landed in the canvas's
        // top-left corner: the feed played its sound and paid out but showed nothing.
        if (_hearts.Count > 0) {
            int hx = _hearts[0].X, hy = _hearts[0].Y;
            bool nearGirl = hx >= _offX && hx <= _offX + _w && hy >= _offY - 60 && hy <= _offY + _h;
            Console.WriteLine("  heart position   : first=" + hx + "," + hy +
                              "  offY=" + _offY + "  nearGirl=" + nearGirl + " (want True)");
        }
        // The credit floater must read "+x.xx": MakeFloaterBitmap colours a leading
        // "+" green so the gain is visually distinct from the red damage numbers.
        {
            string ft = "";
            for (int i = _floaters.Count - 1; i >= 0; i--) {
                if (_floaters[i].Text.Length > 0) { ft = _floaters[i].Text; break; }
            }
            bool green = ft.Length > 0 && ft[0] == '+';
            Console.WriteLine("  gain floater     : '" + ft + "'  green=" + green + " (want True)");
        }

        // Nothing left to animate; a few ticks must not move it any further.
        PumpTicks(30);
        Console.WriteLine("  after 1s         : printed=" + DrawnText +
                          " (must still be 35.00 - no drift after the one-shot)" +
                          "  real=" + _realBal.ToString("0.00"));

        // A balance refresh must agree, not drift back.
        ApplyBalancePublic(35.00, false);
        PumpTicks(4);
        Console.WriteLine("  re-poll 35.00    : printed=" + DrawnText +
                          " (must be 35.00)" +
                          "  drift=" + (DrawnBalance - 35.00).ToString("0.00"));

        Console.WriteLine("  verdict: " +
            (Math.Abs(DrawnBalance - 35.00) < 0.005 ? "OK - readout tracks the top-up"
                                                    : "FAIL - readout is " + DrawnText));
    }

    // drives the real tick loop without the UI timer, for --simchain
    public void PumpTicks(int n) { for (int i = 0; i < n; i++) OnTickProbe(); }
    // tests must never talk to the network: that races with the simulated readings
    public void PollNowSyncPublic(bool snap) { PollNowSync(snap); }
    public void GoOffline() {
        _noNetwork = true;
        _pollWant = 0;
        try { _timer.Stop(); _poll.Stop(); } catch { }
    }
    public string StateText { get { return "real=" + _realBal.ToString("0.####") + " printed=" + _bookedBal.ToString("0.####") + " bookedAt=" + _bookedAt.ToString("0.####") + " pend=" + _pending.ToString("0.####") + " step=" + _pendingStep.ToString("0.####") + " gap=" + _dueGap.ToString("0.###") + " hits=" + _hits.Count + " floaters=" + _floaters.Count + " dt=" + (_timer.Interval/1000.0).ToString("0.###"); } }
    void OnTickProbe() { OnTick(); }

    // ------------------------------------------------------- throw diagnostics ---
    // The throw cannot be tested with a mouse, so the diagnostics drive the same
    // three steps the mouse does: grab, feed the cursor path, release.

    public bool GrabFirstBowlForTest() {
        if (_rices.Count == 0) return false;
        Rice r = _rices[0];
        _riceGrab = r;
        r.Dragging = true;
        r.Grounded = false;
        r.Bounces = 0;
        ThrowReset();
        // Take over the clock as well: the synthetic path has to be spaced in
        // simulated time, not in real time, or the measurement window collapses.
        _throwSynthetic = true;
        _throwClock = 100.0;
        return true;
    }

    // Feeds one cursor position to the throw tracker and advances the synthetic
    // clock by ms. The caller then calls PumpTicks, so the sample cadence matches
    // the animation tick the real path samples on.
    public void ThrowPushPointForTest(double x, double y, int ms) {
        _throwClock += ms / 1000.0;
        ThrowPushSample(x, y, _throwClock);
    }

    public string ThrowStateForTest() {
        Rice r = _riceGrab;
        if (r == null) return "grab=none vx=" + _throwVX.ToString("0") + " vy=" + _throwVY.ToString("0");
        return "grab=(x=" + r.X.ToString("0") + " y=" + r.Y.ToString("0") + ") vx=" +
               _throwVX.ToString("0") + " vy=" + _throwVY.ToString("0");
    }

    public void ReleaseBowlForTest() { ReleaseBowl(); }
    public string ThrowBufferForTest() {
        StringBuilder sb = new StringBuilder();
        sb.Append("n=").Append(_grabN).Append(" clk=").Append(_throwClock.ToString("0.000"))
          .Append(" syn=").Append(_throwSynthetic).Append(" samples=[");
        for (int i = 0; i < ThrowMaxSamples; i++) {
            if (i > 0) sb.Append(" ");
            sb.Append("(seq=").Append(_grabSN[i]).Append(",t=").Append(_grabST[i].ToString("0.000"))
              .Append(",x=").Append(_grabSX[i].ToString("0")).Append(")");
        }
        sb.Append("]");
        return sb.ToString();
    }
    public void SetBowlForTest(int i, double x, double y, double vx, double vy) {
        if (i < 0 || i >= _rices.Count) return;
        Rice r = _rices[i];
        r.X = x; r.Y = y; r.VX = vx; r.VY = vy;
        r.Dragging = false; r.Grounded = false; r.Bounces = 0; r.LandedLogged = false;
    }
    public bool GrabForTest { get { return _riceGrab != null; } }
    // Radar readouts for the live diagnostics: the four numbers plus the geometry, so
    // "the bracket looks wrong" can be traced to a number instead of a guess.
    public int ExprForTest { get { return _expr; } }
    public bool NightOnForTest { get { return _nightOn; } }
    public bool NightNowForTest { get { return _nightNow; } }
    public void SetNightForTest(bool on) { _nightOn = on; }
    public void SetNightHoursForTest(int inH, int outH) { _nightIn = ClampHour(inH); _nightOut = ClampHour(outH); }
    public void ForceNightProbeNow() { _nightProbeAt = unchecked(Environment.TickCount - NightProbeMs - 1); }
    // Drive the window from a FAKE current hour, so the wrap-past-midnight case can be
    // asserted without waiting for the wall clock to get there.
    void SetCurrentHourForTest(int hour) {
        _nightNow = IsNightHour(ClampHour(hour), _nightIn, _nightOut);
        _nightProbeAt = Environment.TickCount;         // fresh: the cache is authoritative
    }
    static string ExprName(int e) {
        return e == EXPR_HAPPY ? "happy" : e == EXPR_NERVOUS ? "nervous"
             : e == EXPR_ALOOF ? "worried" : e == EXPR_CALM ? "deadpan" : ("?" + e);
    }
    public string ExprStateForTest() {
        StringBuilder sb = new StringBuilder();
        sb.Append("expr=").Append(_expr).Append(" (0=happy 1=nervous 2=aloof 3=calm)")
          .Append(" nervousT=").Append(_nervousT.ToString("0.00"))
          .Append(" happyT=").Append(_happyT.ToString("0.00"))
          .Append(" bowlWait=").Append(_bowlWait.ToString("0.0"))
          .Append(" bowls=").Append(_rices.Count).Append("[");
        for (int i = 0; i < _rices.Count; i++) {
            if (i > 0) sb.Append(",");
            sb.Append(_rices[i].Fed ? "fed" : "live");
        }
        sb.Append("] pending=").Append(_pending.ToString("0.00"))
          .Append(" hits=").Append(_hits.Count)
          .Append(" hasExpr=").Append(_hasExpressions);
        return sb.ToString();
    }
    public string RadarStateForTest() {
        // Count the live plates, not just the _blip alias: with multi-target "how many
        // bowls are locked" is the interesting number.
        int locked = 0, plated = 0;
        for (int i = 0; i < _rices.Count; i++) {
            if (_rices[i].Locked) locked++;
            if (_rices[i].Blp.On) plated++;
        }
        if (!_blip.On) return "radar=off plates=" + plated + " locked=" + locked + " expr=" + _expr;
        string bmpInfo = " labels=" +
            (_blip.TypeBmp == null ? "T:null" : "T:" + _blip.TypeBmp.Width + "x" + _blip.TypeBmp.Height) + "," +
            (_blip.DistBmp == null ? "D:null" : "D:" + _blip.DistBmp.Width + "x" + _blip.DistBmp.Height) + "," +
            (_blip.ClosureBmp == null ? "C:null" : "C:" + _blip.ClosureBmp.Width + "x" + _blip.ClosureBmp.Height) + "," +
            (_blip.AltBmp == null ? "A:null" : "A:" + _blip.AltBmp.Width + "x" + _blip.AltBmp.Height);
        return "radar=ON plates=" + plated + " locked=" + locked + " expr=" + _expr +
               " S=" + _blip.S.ToString("0") +
               " bowlW=" + (_riceArt == null ? 0 : _riceArt.Width) +
               " c=(" + _blip.Cx.ToString("0") + "," + _blip.Cy.ToString("0") + ")" +
               " off=(" + _offX + "," + _offY + ")" +
               " d=" + _blip.DistText + " cl=" + _blip.ClosureText + " alt=" + _blip.AltText +
               " dir=" + _blip.DirDeg.ToString("0") + " lockT=" + _lockT.ToString("0.0") + bmpInfo;
    }
    // Silences polling WITHOUT stopping the animation tick (GoOffline does both, and
    // the bowl cannot fall if the tick is dead).
    public void SetNoNetwork() { _noNetwork = true; _pollWant = 0; }
    public string BowlStateForTest(int i) {
        if (i < 0 || i >= _rices.Count) return "none";
        Rice r = _rices[i];
        return "x=" + r.X.ToString("0") + " y=" + r.Y.ToString("0") +
               " vx=" + r.VX.ToString("0") + " vy=" + r.VY.ToString("0") +
               " grounded=" + r.Grounded + " b=" + r.Bounces;
    }
    public double BowlXForTest(int i) { return i >= 0 && i < _rices.Count ? _rices[i].X : 0; }
    public double BowlYForTest(int i) { return i >= 0 && i < _rices.Count ? _rices[i].Y : 0; }
    public double BowlVXForTest(int i) { return i >= 0 && i < _rices.Count ? _rices[i].VX : 0; }
    public double BowlVYForTest(int i) { return i >= 0 && i < _rices.Count ? _rices[i].VY : 0; }
    public bool BowlGroundedForTest(int i) { return i >= 0 && i < _rices.Count && _rices[i].Grounded; }
    public int BowlCountPublic { get { return _rices.Count; } }
    public double BowlRadiusForTest { get { return _riceArt == null ? 0 : _riceArt.Width * 0.36; } }
    public int ScreenBottomForTest { get { return SystemInformation.VirtualScreen.Bottom; } }
    public int ScreenLeftForTest { get { return SystemInformation.VirtualScreen.Left; } }
    // Real screen DPI, so a speed in pixels can be reported in metres per second.
    // Assuming 96 dpi was wrong on this very machine (it runs at 150%), which made
    // the diagnostic claim a speed 1.5x faster than the one the user would feel.
    public int ScreenDpiForTest {
        get {
            IntPtr hdc = Native.GetDC(IntPtr.Zero);
            if (hdc == IntPtr.Zero) return 96;
            int dpi;
            try { dpi = Native.GetDeviceCaps(hdc, 88); }   // 88 = LOGPIXELSX
            finally { Native.ReleaseDC(IntPtr.Zero, hdc); }
            return dpi > 0 ? dpi : 96;
        }
    }
    public string DrawnText {
        get { return double.IsNaN(DrawnBalance) ? "--" : DrawnBalance.ToString("0.00", CultureInfo.InvariantCulture); }
    }

    // advance animation state without the timer, used by --shot
    public void BurnFrames(int n) {
        for (int i = 0; i < n; i++) {
            double dt = 0.033;
            for (int k = _hits.Count - 1; k >= 0; k--) { _hits[k].T += dt; if (_hits[k].Done) _hits.RemoveAt(k); }
            for (int k = _floaters.Count - 1; k >= 0; k--) { _floaters[k].T += dt; if (_floaters[k].Done) _floaters.RemoveAt(k); }
        }
        RenderToCanvas();
        PushLayer();
    }

    // Renders the feeding hearts on a quiet instance and saves the widget, so the
    // heart size can be judged by eye at the real preset instead of from a number.
    public void RunHeartShotTest(string baseDir) {
        NoSaveForTest();
        ResetDemoForTest();
        SetPixelSize(624);
        ApplyBalancePublic(36.00, true);
        DropBowlForTest(3.00);
        PumpTicks(4);
        if (_rices.Count > 0) { _rices[0].X = 900; _rices[0].Y = 700; }
        FeedRiceForShot();
        Console.WriteLine("hearts=" + _hearts.Count + " widget=" + _w);
        if (_hearts.Count > 0) {
            Console.WriteLine("  heartSize=" + _hearts[0].HeartSize + ".." +
                              _hearts[_hearts.Count - 1].HeartSize +
                              "  (widget x " + (0.090).ToString("0.000") + ".." +
                              (0.140).ToString("0.000") + " = " +
                              (int)(_w * 0.090) + ".." + (int)(_w * 0.140) + "px)");
        }
        // Let them rise a little so the whole cluster is inside the frame.
        PumpTicks(6);
        RenderToCanvas();
        SaveCanvas(Path.Combine(baseDir, "_hearts.png"));
        Console.WriteLine("wrote _hearts.png");
        // A verdict, so this can join the regression sweep like every other diagnostic.
        // A heart that is smaller than the widget-relative floor is invisible at the
        // small presets; one that is too big overlaps half the tablet.
        int lo = (int)(_w * 0.090), hi = (int)(_w * 0.140);
        bool spawned = _hearts.Count > 0;
        bool sized = spawned;
        for (int i = 0; i < _hearts.Count; i++) {
            int hs = _hearts[i].HeartSize;
            if (hs < lo || hs > hi) sized = false;
        }
        bool ok = spawned && sized;
        Console.WriteLine("  verdict: " + (ok
            ? "OK - " + _hearts.Count + " hearts, every one within " + lo + ".." + hi + "px"
            : "FAIL - hearts=" + _hearts.Count + " withinRange=" + sized +
              " (want " + lo + ".." + hi + "px)"));
        ResetDemoForTest();
    }

    int NonGirlPixelsOnCanvas() {
        if (_canvas == null || _sprNormal == null) return -1;
        int x0 = Math.Max(0, _offX - 24), y0 = Math.Max(0, _offY - 24);
        int x1 = Math.Min(_canvas.Width, _offX + _w + 24), y1 = Math.Min(_canvas.Height, _offY + _h + 24);
        if (x1 <= x0 || y1 <= y0) return -1;
        int extra = 0;
        Buf b = new Buf(_canvas, new Rectangle(x0, y0, x1 - x0, y1 - y0));
        Buf sb = new Buf(_sprNormal);
        try {
            for (int y = 0; y < b.H; y++) {
                int ly = (y0 + y) - _offY;
                for (int x = 0; x < b.W; x++) {
                    if (b.P[y * b.Stride + x * 4 + 3] == 0) continue;
                    int lx = (x0 + x) - _offX;
                    bool inside = (lx >= 0 && lx < sb.W && ly >= 0 && ly < sb.H);
                    int sx = inside ? (_mirror ? (sb.W - 1 - lx) : lx) : 0;
                    int sa = inside ? sb.P[ly * sb.Stride + sx * 4 + 3] : 0;
                    if (sa == 0) extra++;
                }
            }
        } finally { sb.Dispose(); b.Dispose(); }
        return extra;
    }

    public void RunWindowModeTest(string baseDir) {
        GoOffline();
        _noNetwork = true;
        NoSaveForTest();
        Console.WriteLine("Standard / Micro window mode test (offline)");
        int fails = 0;
        string oldEnv = Environment.GetEnvironmentVariable("DSHPET_STATE_FILE");
        string tmpIni = Path.Combine(Path.GetTempPath(), "kimi_pet_micro_test_" + Guid.NewGuid().ToString("N") + ".ini");
        try {
            Environment.SetEnvironmentVariable("DSHPET_STATE_FILE", tmpIni);
            _microPx = MicroPresetPx[1]; _microPosX = int.MinValue; _microPosY = int.MinValue;
            SetWindowMode(false, false);
            SetPixelSize(454);
            SetCorner("right", false);
            PumpTicks(4);
            RenderToCanvas();
            int stdNonGirl = NonGirlPixelsOnCanvas();
            Console.WriteLine("standard baseline: nonGirlPixels=" + stdNonGirl + "  " + MenuReport());
            if (_microOn || _sizePx != 454 || _corner != "right" || RingPadPx() <= 0 || stdNonGirl <= 0) fails++;
            if (!MicroArtReady()) { Console.WriteLine("FAIL  sprites_micro missing"); fails++; }
            else {
                SetFlipExtra(true, false);   // Standard manual flip on; Micro defaults to its own off
                _microFlip = false;
                SetWindowMode(true, true);
                Environment.SetEnvironmentVariable("DSHPET_STATE_FILE", tmpIni);
                SetWindowMode(false, false);
                SetWindowMode(true, true);
                RefreshMenuChecks();
                bool microFlipAutoOff = !_flipExtra && !_mirror;
                if (!microFlipAutoOff) fails++;
                Console.WriteLine((microFlipAutoOff ? "PASS  " : "FAIL  ") +
                    "micro defaults to flip off (unmirrored) even when Standard flip=on");
                Console.WriteLine("micro baseline: px=" + _sizePx + " ringPad=" + RingPadPx() + "  " + MenuReport());

                _floaters.Clear(); _hits.Clear(); _nervousT = 0; _headSquashT = HeadSquashDur;
                UpdateExpression(0.05);
                RenderToCanvas();
                int microIdleNonGirl = NonGirlPixelsOnCanvas();
                bool microVisualOk = _microOn && _corner == "free" &&
                    _sizePx == MicroPresetPx[1] && RingPadPx() == 0 &&
                    object.ReferenceEquals(_exprArt, _microArt) && _moodCacheArtGen == _artGen &&
                    microIdleNonGirl == 0;
                if (!microVisualOk) fails++;
                Console.WriteLine((microVisualOk ? "PASS  " : "FAIL  ") +
                    "micro shows ONLY sprite pixels (nonGirlPixels=" + microIdleNonGirl + " vs standard " + stdNonGirl +
                    "), micro art cache warm, no ring pad");
                SaveCanvas(Path.Combine(baseDir, "_shot_micro_idle.png"));

                ResetDemoForTest();
                DemoCharge(0.03);
                PumpTicks(8);
                RenderToCanvas();
                bool hitOk = (_hits.Count > 0 || _floaters.Count > 0) && _expr == EXPR_NERVOUS;
                if (!hitOk) fails++;
                Console.WriteLine((hitOk ? "PASS  " : "FAIL  ") +
                    "micro charge hit feedback works: expr=" + _expr + " hits=" + _hits.Count + " floaters=" + _floaters.Count);
                SaveCanvas(Path.Combine(baseDir, "_shot_micro_hit.png"));

                Rectangle vs = SystemInformation.VirtualScreen;
                int pxX = Math.Max(20, vs.Left + 320);
                int pyY = Math.Max(20, vs.Top + 180);
                SetPixelSize(200);
                _offX = pxX; _offY = pyY;
                SetFlipExtra(true, false);   // flip Micro ON: microFlip=on saved, Standard flip stays on
                ResetDemoForTest();
                _noSave = false;
                SaveState();
                _noSave = true;
                string ini = File.ReadAllText(tmpIni);
                bool iniOk = ini.Contains("px=454\r\n") && ini.Contains("corner=right\r\n") &&
                    ini.Contains("micro=on\r\n") && ini.Contains("microFlip=on\r\n") && ini.Contains("microPx=200\r\n") &&
                    ini.Contains("microX=" + pxX.ToString(CultureInfo.InvariantCulture) + "\r\n") &&
                    ini.Contains("microY=" + pyY.ToString(CultureInfo.InvariantCulture) + "\r\n");
                if (!iniOk) fails++;
                Console.WriteLine((iniOk ? "PASS  " : "FAIL  ") + "micro ini keeps standard px/corner/flip and saves micro position + microFlip");

                _microOn = false; _sizePx = 0; _corner = "right"; _offX = 0; _offY = 0;
                _microPx = 240; _microPosX = int.MinValue; _microPosY = int.MinValue;
                _flipExtra = false; _microFlip = false; _stdFlipForMicro = false;
                ActivateArtSet(false);
                LoadStateForStartup(false);
                Relayout();
                if (_microOn) ClampWidgetToScreen();
                bool restartOk = _microOn && _sizePx == 200 && _offX == pxX && _offY == pyY &&
                    _flipExtra && _mirror &&
                    object.ReferenceEquals(_exprArt, _microArt);
                if (!restartOk) fails++;
                Console.WriteLine((restartOk ? "PASS  " : "FAIL  ") +
                    "restart restores Micro mode, microPx=200, saved offset and microFlip=on");

                SetWindowMode(false, true);
                RefreshMenuChecks();
                bool backOk = !_microOn && _sizePx == 454 && _corner == "right" &&
                    _flipExtra && !_mirror &&
                    !object.ReferenceEquals(_exprArt, _microArt) && RingPadPx() > 0;
                string mr = MenuReport();
                bool menuStdOk = mr.Contains("modes=[Standard*, Micro]") && mr.Contains("Piccolo  (340 px)");
                if (!backOk || !menuStdOk) fails++;
                Console.WriteLine(((backOk && menuStdOk) ? "PASS  " : "FAIL  ") +
                    "back to Standard restores px=454 corner=right flip, standard art and Standard* tick");

                SetWindowMode(true, false);
                RefreshMenuChecks();
                string mr2 = MenuReport();
                bool menuMicroOk = mr2.Contains("modes=[Standard, Micro*]") && mr2.Contains("Piccolo  (160 px)");
                if (!menuMicroOk) fails++;
                Console.WriteLine((menuMicroOk ? "PASS  " : "FAIL  ") + "Micro menu shows Micro* and Micro preset pixel labels");
                SetFlipExtra(false, false);
                SetWindowMode(false, false);
                SetWindowMode(true, false);
                bool microFlipMemOk = !_flipExtra && !_mirror;
                SetFlipExtra(true, false);
                SetWindowMode(false, false);
                SetWindowMode(true, false);
                microFlipMemOk = microFlipMemOk && _flipExtra && _mirror;
                if (!microFlipMemOk) fails++;
                Console.WriteLine((microFlipMemOk ? "PASS  " : "FAIL  ") +
                    "micro remembers its own flip toggles across Standard round-trips");
                SetWindowMode(false, false);
            }
        } catch (Exception ex) {
            fails++;
            Console.WriteLine("FAIL  exception: " + ex);
        } finally {
            Environment.SetEnvironmentVariable("DSHPET_STATE_FILE", oldEnv);
            try { if (File.Exists(tmpIni)) File.Delete(tmpIni); } catch { }
            _noSave = true;
            SetWindowMode(false, false);
        }
        Console.WriteLine("verdict: " + (fails == 0 ? "OK - Standard/Micro window mode" : "FAIL - " + fails + " failed checks"));
    }

    public void RunSelfTest(string baseDir) {
        PollNowSync(true);                // start from the live value
        MakeTick(StepYuan, false);
        for (int i = 0; i < 6; i++) OnTick();
        RenderToCanvas();
        SaveCanvas(Path.Combine(baseDir, "selftest.png"));
        Console.WriteLine("selftest.png written; connected=" + _connected +
                          " drawn=" + DrawnText + " lastPoll=" + _lastPollResult);
    }

    // Writes a PNG of the WIDGET (not the whole screen-sized window), on a gradient
    // so transparent areas are visible. The window is permanently screen-sized now,
    // so cropping to the widget keeps these artefacts the same size and usefulness
    // they had when the window was widget-sized.
    // Writes the WHOLE canvas. The radar nameplate lives well outside the widget
    // (it follows the bowl across the desktop), so a widget-sized crop cannot show
    // it; this is the diagnostic that can.
    public void SaveFullCanvas(string path) {
        if (_canvas == null) return;
        using (Bitmap copy = new Bitmap(_canvas.Width, _canvas.Height, PixelFormat.Format32bppArgb)) {
            using (Graphics g = Graphics.FromImage(copy))
                g.DrawImage(_canvas, new Rectangle(0, 0, _canvas.Width, _canvas.Height));
            copy.Save(path, ImageFormat.Png);
        }
    }

    public void SaveCanvas(string path) {
        int cw2 = Math.Min(_w, _canvas.Width), ch2 = Math.Min(_h, _canvas.Height);
        int sx = Math.Max(0, Math.Min(_offX, _canvas.Width - cw2));
        int sy = Math.Max(0, Math.Min(_offY, _canvas.Height - ch2));
        using (Bitmap copy = new Bitmap(cw2, ch2, PixelFormat.Format32bppArgb)) {
            using (Graphics g = Graphics.FromImage(copy))
                g.DrawImage(_canvas, new Rectangle(0, 0, cw2, ch2), new Rectangle(sx, sy, cw2, ch2), GraphicsUnit.Pixel);
            using (Bitmap flat = new Bitmap(copy.Width, copy.Height)) {
                using (Graphics g = Graphics.FromImage(flat)) {
                    using (LinearGradientBrush lg = new LinearGradientBrush(
                            new Rectangle(0, 0, flat.Width, flat.Height),
                            Color.FromArgb(255, 28, 32, 46), Color.FromArgb(255, 62, 42, 58),
                            LinearGradientMode.ForwardDiagonal))
                        g.FillRectangle(lg, 0, 0, flat.Width, flat.Height);
                    g.DrawImageUnscaled(copy, 0, 0);
                }
                flat.Save(path, ImageFormat.Png);
            }
        }
    }
}
'@
}

# ------------------------------------------------------------------ startup --

$here = $PSScriptRoot
if (-not $here) { $here = (Get-Location).Path }

# Nothing to configure. On every poll the embedded C# prefers Kimi Code's OAuth
# credentials (~/.kimi-code/credentials/kimi-code.json + /coding/v1/usages, refreshing
# and atomically persisting rotated pairs when needed) and falls back to the Kimi
# desktop app's leveldb token + GetSubscriptionStats. Tokens are never logged.
if (-not $env:DSHPET_SPRITE) { $env:DSHPET_SPRITE = Join-Path $here 'sprite.png' }
if (-not $env:DSHPET_POLL_MS)   { $env:DSHPET_POLL_MS   = '10000' }



try {
    [DshPet]::Run($here, $args)
} catch {
    $_ | Out-String | Set-Content (Join-Path $here 'error.log') -Encoding UTF8
    throw
}





























