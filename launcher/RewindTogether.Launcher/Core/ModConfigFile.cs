using System;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace RewindTogether.Launcher.Core;

/// <summary>
/// One true/false line of the player's Rewind Together config.lua, read or changed in place.
/// The player's file is never rewritten wholesale: only the one "Config.Key = true|false" line
/// changes (its comment and everything else stay byte for byte), and a key the file does not
/// have yet is added just above "return Config". Used for the Diagnostics switch
/// "Send my Rewind Together log to the host" (Config.ShareLogWithHost, sharelog.lua).
/// </summary>
public static class ModConfigFile
{
    public const string ShareLogWithHost = "ShareLogWithHost";

    private static Regex LineFor(string key) =>
        new(@"^(?<pre>[ \t]*Config\." + Regex.Escape(key) + @"[ \t]*=[ \t]*)(?<val>true|false)\b",
            RegexOptions.Multiline);

    /// <summary>The key's value in config.lua text, or null when the file has no such line.</summary>
    public static bool? ReadBool(string text, string key)
    {
        var m = LineFor(key).Match(text ?? "");
        return m.Success ? m.Groups["val"].Value == "true" : null;
    }

    /// <summary>The text with only that key's line changed (or added above "return Config").</summary>
    public static string SetBool(string text, string key, bool value)
    {
        text ??= "";
        string v = value ? "true" : "false";
        var re = LineFor(key);
        if (re.IsMatch(text))
            return re.Replace(text, m => m.Groups["pre"].Value + v, 1);
        string nl = text.Contains("\r\n") ? "\r\n" : "\n";
        string line = $"Config.{key} = {v}{nl}";
        var ret = new Regex(@"^return[ \t]+Config\b", RegexOptions.Multiline).Match(text);
        if (ret.Success) return text.Insert(ret.Index, line);
        if (text.Length > 0 && !text.EndsWith("\n")) text += nl;
        return text + line;
    }

    /// <summary>The installed mod's config.lua, or null when it is not there.</summary>
    public static string? PathFor(GameInstall? game)
    {
        if (game is null) return null;
        string p = Path.Combine(game.RewindTogetherDir, "Scripts", "config.lua");
        return File.Exists(p) ? p : null;
    }

    public static bool? ReadFile(string? path, string key)
    {
        try { return path is null ? null : ReadBool(File.ReadAllText(path), key); }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
    }

    /// <summary>Changes the one line on disk, keeping the file's encoding (BOM or not). False on failure.</summary>
    public static bool WriteFile(string? path, string key, bool value)
    {
        if (path is null) return false;
        try
        {
            byte[] raw = File.ReadAllBytes(path);
            bool bom = raw.Length >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF;
            string text = new UTF8Encoding(false).GetString(raw, bom ? 3 : 0, raw.Length - (bom ? 3 : 0));
            string updated = SetBool(text, key, value);
            if (updated == text) return true;
            string tmp = path + ".tmp";
            File.WriteAllText(tmp, updated, new UTF8Encoding(bom));
            File.Move(tmp, path, overwrite: true);
            return true;
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }
}
