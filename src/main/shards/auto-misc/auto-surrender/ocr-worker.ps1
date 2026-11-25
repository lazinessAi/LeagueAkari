$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

function Write-Result($value) {
  [Console]::WriteLine(($value | ConvertTo-Json -Compress -Depth 5))
}

try {
  # Yield CPU scheduling priority to the game. Keep all image/OCR work out of Electron's main thread.
  [Diagnostics.Process]::GetCurrentProcess().PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal
  Add-Type -AssemblyName System.Runtime.WindowsRuntime
  Add-Type -AssemblyName System.Drawing
  $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType=WindowsRuntime]
  $null = [Windows.Globalization.Language, Windows.Globalization, ContentType=WindowsRuntime]
  $null = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Graphics.Imaging, ContentType=WindowsRuntime]

  $script:asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.IsGenericMethod -and
    $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
  } | Select-Object -First 1

  $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage(
    [Windows.Globalization.Language]::new('zh-Hans-CN'))
  $chatEngine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage(
    [Windows.Globalization.Language]::new('zh-Hans-CN'))
  if ($null -eq $engine -or $null -eq $chatEngine) {
    Write-Result @{ type = 'error'; error = 'ocr-language-unavailable' }
    exit 1
  }

  # This helper owns its DPI context; Electron's process is left untouched.
  $compiler = [CodeDom.Compiler.CompilerParameters]::new()
  $compiler.CompilerOptions = '/optimize+'
  $null = $compiler.ReferencedAssemblies.Add('System.dll')
  $null = $compiler.ReferencedAssemblies.Add('System.Drawing.dll')
  Add-Type -CompilerParameters $compiler -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

public static class AkariSurrenderCapture {
  [StructLayout(LayoutKind.Sequential)] struct Rect { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
  [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr window, out Rect rect);
  [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr window, ref Point point);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

  static Rectangle RegionBounds(int width, int height, double[] region) {
    int left = (int)(width * region[0] / 100), top = (int)(height * region[1] / 100);
    int w = Math.Min(width - left, Math.Max(1, (int)(width * region[2] / 100)));
    int h = Math.Min(height - top, Math.Max(1, (int)(height * region[3] / 100)));
    return new Rectangle(left, top, w, h);
  }

  static Bitmap[] Crop(Bitmap source, Rectangle chat, Rectangle panel) {
    var chatBitmap = Crop(source, chat);
    try {
      return new[] { chatBitmap, Crop(source, panel) };
    } catch { chatBitmap.Dispose(); throw; }
  }

  static Bitmap Crop(Bitmap source, Rectangle bounds) {
    // Clone may retain an indexed PNG's pixel format. Normalize to writable BGRA for LockBits.
    var bitmap = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppArgb);
    try {
      using (var graphics = Graphics.FromImage(bitmap)) {
        graphics.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
        graphics.DrawImage(source, new Rectangle(0, 0, bounds.Width, bounds.Height), bounds, GraphicsUnit.Pixel);
      }
      return bitmap;
    } catch { bitmap.Dispose(); throw; }
  }

  // Image-file smoke checks use the same pixel bounds and cropping as live capture.
  public static Bitmap[] Crop(Bitmap source, double[] chat, double[] panel) {
    return Crop(source, RegionBounds(source.Width, source.Height, chat), RegionBounds(source.Width, source.Height, panel));
  }

  public static Bitmap[] Capture(double[] chat, double[] panel) {
    var window = GetForegroundWindow();
    uint pid;
    GetWindowThreadProcessId(window, out pid);
    // A window may disappear while Alt-Tab is changing focus.
    try {
      using (var process = Process.GetProcessById((int)pid)) {
        if (!String.Equals(process.ProcessName, "League of Legends", StringComparison.OrdinalIgnoreCase)) return null;
      }
    } catch (ArgumentException) { return null; }
      catch (InvalidOperationException) { return null; }
    Rect rect;
    var origin = new Point();
    if (!GetClientRect(window, out rect) || !ClientToScreen(window, ref origin)) return null;
    int clientWidth = rect.Right - rect.Left, clientHeight = rect.Bottom - rect.Top;
    if (clientWidth <= 0 || clientHeight <= 0) return null;
    var chatBounds = RegionBounds(clientWidth, clientHeight, chat);
    var panelBounds = RegionBounds(clientWidth, clientHeight, panel);
    var captureBounds = Rectangle.Union(chatBounds, panelBounds);
    // One screen read for both regions; default regions only copy the bottom half.
    using (var bitmap = new Bitmap(captureBounds.Width, captureBounds.Height, PixelFormat.Format32bppArgb)) {
      using (var graphics = Graphics.FromImage(bitmap)) {
        graphics.CopyFromScreen(origin.X + captureBounds.Left, origin.Y + captureBounds.Top, 0, 0, bitmap.Size);
      }
      if (GetForegroundWindow() != window) return null;
      chatBounds.Offset(-captureBounds.Left, -captureBounds.Top);
      panelBounds.Offset(-captureBounds.Left, -captureBounds.Top);
      return Crop(bitmap, chatBounds, panelBounds);
    }
  }

  static readonly System.Reflection.MethodInfo AsBuffer = Array.Find(AppDomain.CurrentDomain.GetAssemblies(), assembly => assembly.GetName().Name == "System.Runtime.WindowsRuntime")
    .GetType("System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions").GetMethod("AsBuffer", new[] { typeof(byte[]) });

  // Keep byte[] inside C#: passing megapixel arrays through PowerShell boxes/copies each element.
  // Resolve the standard .NET buffer adapter without adding SDK/winmd compiler dependencies.
  public static object PixelBuffer(Bitmap bitmap) {
    var data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
    try {
      var pixels = new byte[bitmap.Width * bitmap.Height * 4];
      for (int y = 0; y < bitmap.Height; y++) {
        Marshal.Copy(IntPtr.Add(data.Scan0, y * data.Stride), pixels, y * bitmap.Width * 4, bitmap.Width * 4);
      }
      return AsBuffer.Invoke(null, new object[] { pixels });
    } finally { bitmap.UnlockBits(data); }
  }

  public static Bitmap PreparePanel(Bitmap source, int maxDimension) {
    double scale = Math.Min(2.0, (double)maxDimension / Math.Max(source.Width, source.Height));
    var scaled = new Bitmap(Math.Max(1, (int)(source.Width * scale)), Math.Max(1, (int)(source.Height * scale)), PixelFormat.Format32bppArgb);
    using (var graphics = Graphics.FromImage(scaled)) {
      graphics.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
      graphics.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.NearestNeighbor;
      graphics.PixelOffsetMode = System.Drawing.Drawing2D.PixelOffsetMode.Half;
      graphics.DrawImage(source, new Rectangle(0, 0, scaled.Width, scaled.Height), 0, 0, source.Width, source.Height, GraphicsUnit.Pixel);
    }
    return scaled;
  }

  public sealed class GrayImage {
    public int Width, Height;
    public object Buffer;
  }

  public static GrayImage PrepareChat(Bitmap source, int maxDimension) {
    var bitmap = source;
    var data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
    var bands = new List<Rectangle>();
    var gray = new byte[bitmap.Width * bitmap.Height];
    try {
      var pixels = new byte[data.Stride * data.Height];
      int left = bitmap.Width, right = -1, top = -1, lastRow = -1;
      Marshal.Copy(data.Scan0, pixels, 0, pixels.Length);
      for (int y = 0; y < bitmap.Height; y++) {
        int rowLeft = bitmap.Width, rowRight = -1;
        for (int x = 0; x < bitmap.Width; x++) {
          int i = y * data.Stride + x * 4;
          int b = pixels[i], g = pixels[i + 1], r = pixels[i + 2];
          bool yellow = r > 130 && g > 80 && r > b * 1.35 && g > b * 1.2;
          if (yellow) { rowLeft = Math.Min(rowLeft, x); rowRight = x; }
          gray[y * bitmap.Width + x] = yellow ? (byte)0 : (byte)255;
        }
        // Only remove empty yellow-mask rows, keeping an 8px gap within glyphs/lines intact.
        if (rowRight >= 0) {
          if (top >= 0 && y - lastRow > 8) {
            bands.Add(Rectangle.FromLTRB(Math.Max(0, left-4), Math.Max(0, top-4), Math.Min(bitmap.Width, right+5), Math.Min(bitmap.Height, lastRow+5)));
            top = -1; left = bitmap.Width; right = -1;
          }
          if (top < 0) top = y;
          left = Math.Min(left, rowLeft); right = Math.Max(right, rowRight); lastRow = y;
        }
      }
      if (top >= 0) bands.Add(Rectangle.FromLTRB(Math.Max(0, left-4), Math.Max(0, top-4), Math.Min(bitmap.Width, right+5), Math.Min(bitmap.Height, lastRow+5)));
    } finally { bitmap.UnlockBits(data); }
    if (bands.Count == 0) return null;
    int width = 1, height = 0;
    foreach (var band in bands) { width = Math.Max(width, band.Width); height += band.Height + 8; }
    var compact = new byte[width * height];
    for (int i = 0; i < compact.Length; i++) compact[i] = 255;
    int targetY = 0;
    foreach (var band in bands) {
      for (int y = 0; y < band.Height; y++) {
        System.Buffer.BlockCopy(gray, (band.Top + y) * bitmap.Width + band.Left, compact, (targetY + y) * width, band.Width);
      }
      targetY += band.Height + 8;
    }
    // Smooth grayscale sampling retains small Chinese glyphs without a costly GDI+ BGRA resize.
    double scale = Math.Min(2.0, (double)maxDimension / Math.Max(width, height));
    int scaledWidth = Math.Max(1, (int)(width * scale)), scaledHeight = Math.Max(1, (int)(height * scale));
    var scaled = ResizeGray(compact, width, height, scaledWidth, scaledHeight);
    return new GrayImage { Width = scaledWidth, Height = scaledHeight, Buffer = AsBuffer.Invoke(null, new object[] { scaled }) };
  }

  static byte[] ResizeGray(byte[] source, int width, int height, int targetWidth, int targetHeight) {
    if (targetWidth == width * 2 && targetHeight == height * 2) {
      var doubled = new byte[targetWidth * targetHeight];
      for (int y = 0; y < height; y++) {
        int row = y * width, nextRow = Math.Min(y + 1, height - 1) * width;
        int targetRow = y * 2 * targetWidth;
        for (int x = 0; x < width; x++) {
          int nextX = Math.Min(x + 1, width - 1), column = x * 2;
          int current = source[row + x], rightPixel = source[row + nextX];
          int below = source[nextRow + x], diagonal = source[nextRow + nextX];
          doubled[targetRow + column] = (byte)current;
          doubled[targetRow + column + 1] = (byte)((current + rightPixel + 1) >> 1);
          doubled[targetRow + targetWidth + column] = (byte)((current + below + 1) >> 1);
          doubled[targetRow + targetWidth + column + 1] = (byte)((current + rightPixel + below + diagonal + 2) >> 2);
        }
      }
      return doubled;
    }
    var left = new int[targetWidth];
    var right = new int[targetWidth];
    var horizontalWeight = new int[targetWidth];
    for (int x = 0; x < targetWidth; x++) {
      double position = Math.Min(width - 1, (double)x * width / targetWidth);
      left[x] = (int)position;
      right[x] = Math.Min(width - 1, left[x] + 1);
      horizontalWeight[x] = (int)((position - left[x]) * 256);
    }
    var output = new byte[targetWidth * targetHeight];
    for (int y = 0; y < targetHeight; y++) {
      double position = Math.Min(height - 1, (double)y * height / targetHeight);
      int top = (int)position, bottom = Math.Min(height - 1, top + 1);
      int verticalWeight = (int)((position - top) * 256);
      top *= width; bottom *= width;
      int row = y * targetWidth;
      for (int x = 0; x < targetWidth; x++) {
        int weight = horizontalWeight[x];
        int upper = source[top + left[x]] * (256 - weight) + source[top + right[x]] * weight;
        int lower = source[bottom + left[x]] * (256 - weight) + source[bottom + right[x]] * weight;
        output[row + x] = (byte)((upper * (256 - verticalWeight) + lower * verticalWeight + 32768) >> 16);
      }
    }
    return output;
  }
}
'@
  $null = [AkariSurrenderCapture]::SetProcessDPIAware()
  Write-Result @{ type = 'ready' }
} catch {
  Write-Result @{ type = 'error'; error = 'ocr-initialization-failed' }
  exit 1
}

function Prepare-OcrBitmap([Drawing.Bitmap]$bitmap, [bool]$vote) {
  $prepared = $null
  $softwareBitmap = $null
  try {
    if ($vote) {
      $prepared = [AkariSurrenderCapture]::PreparePanel($bitmap, [Windows.Media.Ocr.OcrEngine]::MaxImageDimension)
      $softwareBitmap = [Windows.Graphics.Imaging.SoftwareBitmap]::new(
        [Windows.Graphics.Imaging.BitmapPixelFormat]::Bgra8, $prepared.Width, $prepared.Height,
        [Windows.Graphics.Imaging.BitmapAlphaMode]::Ignore)
      $softwareBitmap.CopyFromBuffer([AkariSurrenderCapture]::PixelBuffer($prepared))
    } else {
      $gray = [AkariSurrenderCapture]::PrepareChat($bitmap, [Windows.Media.Ocr.OcrEngine]::MaxImageDimension)
      if ($null -eq $gray) { return $null }
      $softwareBitmap = [Windows.Graphics.Imaging.SoftwareBitmap]::new(
        [Windows.Graphics.Imaging.BitmapPixelFormat]::Gray8, $gray.Width, $gray.Height,
        [Windows.Graphics.Imaging.BitmapAlphaMode]::Ignore)
      $softwareBitmap.CopyFromBuffer($gray.Buffer)
    }
    $output = $softwareBitmap
    $softwareBitmap = $null
    return $output
  } finally {
    foreach ($resource in @($softwareBitmap, $prepared)) {
      if ($null -ne $resource) { $resource.Dispose() }
    }
  }
}

while ($null -ne ($line = [Console]::ReadLine())) {
  $request = $null
  $bitmaps = $null
  $panelBitmap = $null
  $chatBitmap = $null
  $panelTask = $null
  $chatTask = $null
  try {
    $request = $line | ConvertFrom-Json
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $chat = $request.regions.chat
    $panel = $request.regions.panel
    $chatBounds = [double[]]@($chat.x, $chat.y, $chat.width, $chat.height)
    $panelBounds = [double[]]@($panel.x, $panel.y, $panel.width, $panel.height)
    if ($request.image) {
      $inputStream = [IO.MemoryStream]::new([Convert]::FromBase64String($request.image))
      try {
        $image = [Drawing.Bitmap]::new($inputStream)
        try { $bitmaps = [AkariSurrenderCapture]::Crop($image, $chatBounds, $panelBounds) }
        finally { $image.Dispose() }
      } finally { $inputStream.Dispose() }
    } else {
      $bitmaps = [AkariSurrenderCapture]::Capture($chatBounds, $panelBounds)
    }
    if ($null -eq $bitmaps) {
      Write-Result @{ id = $request.id; type = 'result'; chatText = ''; panelText = ''; skipped = $true; durationMs = 0 }
      continue
    }
    $captureMs = $timer.ElapsedMilliseconds
    # Separate engines recognize the two crops concurrently, still sharing one screen capture.
    $panelBitmap = Prepare-OcrBitmap $bitmaps[1] $true
    $panelPreparedMs = $timer.ElapsedMilliseconds
    $panelTask = $script:asTask.MakeGenericMethod([Windows.Media.Ocr.OcrResult]).Invoke(
      $null, @($engine.RecognizeAsync($panelBitmap)))
    $chatBitmap = Prepare-OcrBitmap $bitmaps[0] $false
    $preparedMs = $timer.ElapsedMilliseconds
    $tasks = @($panelTask)
    if ($null -ne $chatBitmap) {
      $chatTask = $script:asTask.MakeGenericMethod([Windows.Media.Ocr.OcrResult]).Invoke(
        $null, @($chatEngine.RecognizeAsync($chatBitmap)))
      $tasks += $chatTask
    }
    $null = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]$tasks).GetAwaiter().GetResult()
    $panelText = $panelTask.GetAwaiter().GetResult().Text
    $chatText = ''
    if ($null -ne $chatTask) { $chatText = $chatTask.GetAwaiter().GetResult().Text }
    $response = @{ id = $request.id; type = 'result'; chatText = $chatText; panelText = $panelText; durationMs = $timer.ElapsedMilliseconds; skipped = $false }
    if ($request.profile) {
      $response.timings = @{ captureMs = $captureMs; panelPrepareMs = $panelPreparedMs - $captureMs; chatPrepareMs = $preparedMs - $panelPreparedMs; recognizeWaitMs = $timer.ElapsedMilliseconds - $preparedMs }
    }
    Write-Result $response
  } catch {
    Write-Result @{ id = $request.id; type = 'error'; error = 'ocr-scan-failed' }
  } finally {
    # A later preparation/start failure must not dispose pixels still used by the other engine.
    foreach ($task in @($panelTask, $chatTask)) {
      if ($null -ne $task) { try { $null = $task.GetAwaiter().GetResult() } catch {} }
    }
    foreach ($bitmap in @($panelBitmap, $chatBitmap)) {
      if ($null -ne $bitmap) { $bitmap.Dispose() }
    }
    foreach ($bitmap in $bitmaps) {
      if ($null -ne $bitmap) { $bitmap.Dispose() }
    }
  }
}
