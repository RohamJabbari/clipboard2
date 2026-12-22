using System.Buffers.Binary;
using System.IO.Compression;
using System.Text;
using ZXing;
using ZXing.Common;
using ZXing.QrCode;

namespace Clipboard2.Core;

/// <summary>QR codes with ZXing.Net: finding an otpauth link in a copied image, and drawing one for Show Secret / QR,
/// Wi-Fi networks and share links.</summary>
public static class QrCodes
{
    /// <summary>The text of a QR code in a BGRA32 image, or null.</summary>
    public static string? Decode(byte[] bgra, int width, int height)
    {
        if (width <= 0 || height <= 0 || bgra.Length < width * height * 4) return null;
        var reader = new BarcodeReaderGeneric
        {
            AutoRotate = true,
            Options = new DecodingOptions { PossibleFormats = [BarcodeFormat.QR_CODE], TryHarder = true },
        };
        try
        {
            return reader.Decode(new RGBLuminanceSource(bgra, width, height, RGBLuminanceSource.BitmapFormat.BGRA32))?.Text;
        }
        catch (Exception ex) when (ex is ArgumentException or IndexOutOfRangeException or ReaderException)
        {
            return null;
        }
    }

    /// <summary>The otpauth link a captured image shows as a QR code, or null.</summary>
    public static string? FindOtpAuth(byte[] bgra, int width, int height) =>
        Decode(bgra, width, height) is { } text && OtpAuthUri.IsOtpAuth(text) ? text.Trim() : null;

    /// <summary>The modules of a QR code for <paramref name="text"/> (true = dark), including a 2-module quiet zone.</summary>
    public static bool[,] Encode(string text)
    {
        var matrix = new QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, 0, 0,
            new Dictionary<EncodeHintType, object> { [EncodeHintType.MARGIN] = 2, [EncodeHintType.ERROR_CORRECTION] = ZXing.QrCode.Internal.ErrorCorrectionLevel.M });
        var result = new bool[matrix.Width, matrix.Height];
        for (var x = 0; x < matrix.Width; x++)
            for (var y = 0; y < matrix.Height; y++)
                result[x, y] = matrix[x, y];
        return result;
    }

    /// <summary>A grayscale PNG with one pixel per module, quiet zone included: what a Wi-Fi share link carries for the
    /// page to show scaled up (docs/features/sharing.md → Share links).</summary>
    public static byte[] ModulePng(string text)
    {
        var modules = Encode(text);
        int w = modules.GetLength(0), h = modules.GetLength(1);
        var rows = new byte[h * (w + 1)];   // each row: filter type 0, then one byte per pixel
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
                rows[y * (w + 1) + 1 + x] = modules[x, y] ? (byte)0 : (byte)255;
        using var compressed = new MemoryStream();
        using (var zlib = new ZLibStream(compressed, CompressionLevel.Optimal, leaveOpen: true)) zlib.Write(rows);
        var header = new byte[13];
        BinaryPrimitives.WriteInt32BigEndian(header, w);
        BinaryPrimitives.WriteInt32BigEndian(header.AsSpan(4), h);
        header[8] = 8;   // bit depth; colour type 0 (grayscale), default compression, filter and interlace
        using var png = new MemoryStream();
        png.Write([0x89, (byte)'P', (byte)'N', (byte)'G', 0x0D, 0x0A, 0x1A, 0x0A]);
        WriteChunk(png, "IHDR", header);
        WriteChunk(png, "IDAT", compressed.ToArray());
        WriteChunk(png, "IEND", []);
        return png.ToArray();
    }

    private static void WriteChunk(Stream png, string type, byte[] data)
    {
        Span<byte> number = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(number, data.Length);
        png.Write(number);
        var typed = new byte[4 + data.Length];
        Encoding.ASCII.GetBytes(type).CopyTo(typed, 0);
        data.CopyTo(typed, 4);
        png.Write(typed);
        BinaryPrimitives.WriteUInt32BigEndian(number, Crc32(typed));
        png.Write(number);
    }

    private static readonly uint[] CrcTable = [.. Enumerable.Range(0, 256).Select(n =>
    {
        var c = (uint)n;
        for (var k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
        return c;
    })];

    /// <summary>The PNG chunk checksum (ISO 3309 CRC-32).</summary>
    private static uint Crc32(byte[] bytes)
    {
        var c = 0xFFFFFFFFu;
        foreach (var b in bytes) c = CrcTable[(c ^ b) & 0xFF] ^ (c >> 8);
        return c ^ 0xFFFFFFFFu;
    }

    /// <summary>Draws <see cref="Encode"/>'s modules as a BGRA32 image, <paramref name="scale"/> pixels per module.</summary>
    public static (byte[] Bgra, int Width, int Height) Render(string text, int scale = 6)
    {
        var modules = Encode(text);
        int w = modules.GetLength(0) * scale, h = modules.GetLength(1) * scale;
        var pixels = new byte[w * h * 4];
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
            {
                var v = modules[x / scale, y / scale] ? (byte)0 : (byte)255;
                var i = (y * w + x) * 4;
                pixels[i] = pixels[i + 1] = pixels[i + 2] = v;
                pixels[i + 3] = 255;
            }
        return (pixels, w, h);
    }
}
