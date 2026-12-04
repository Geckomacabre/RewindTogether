using System.Text;
using RewindTogether.Launcher.Core;
using Xunit;

namespace RewindTogether.Launcher.Tests;

/// <summary>The Diagnostics switch "Send my Rewind Together log to the host" (Config.ShareLogWithHost).</summary>
public class ModConfigFileTests
{
    private const string Sample =
        "-- my own note\r\n" +
        "Config.LogToFile = true\r\n" +
        "Config.ShareLogWithHost = false   -- keep this comment\r\n" +
        "Config.ShareLogVerbose = false\r\n" +
        "return Config\r\n";

    [Fact]
    public void Reads_the_value_and_null_when_missing()
    {
        Assert.False(ModConfigFile.ReadBool(Sample, "ShareLogWithHost"));
        Assert.True(ModConfigFile.ReadBool(Sample, "LogToFile"));
        Assert.Null(ModConfigFile.ReadBool(Sample, "NoSuchKey"));
        // A longer key with the same start is a different line.
        Assert.False(ModConfigFile.ReadBool("Config.ShareLogWithHostX = true\nConfig.ShareLogWithHost = false\n", "ShareLogWithHost"));
    }

    [Fact]
    public void Changes_only_that_line_and_keeps_the_rest_byte_for_byte()
    {
        string on = ModConfigFile.SetBool(Sample, "ShareLogWithHost", true);
        Assert.Equal(Sample.Replace("Config.ShareLogWithHost = false", "Config.ShareLogWithHost = true"), on);
        Assert.Equal(Sample, ModConfigFile.SetBool(on, "ShareLogWithHost", false));
    }

    [Fact]
    public void A_config_without_the_key_gets_it_above_return_Config()
    {
        string old = "Config.LogToFile = true\nreturn Config\n";
        string updated = ModConfigFile.SetBool(old, "ShareLogWithHost", true);
        Assert.Equal("Config.LogToFile = true\nConfig.ShareLogWithHost = true\nreturn Config\n", updated);
        Assert.True(ModConfigFile.ReadBool(updated, "ShareLogWithHost"));
    }

    [Fact]
    public void Writes_the_file_in_place_keeping_its_BOM()
    {
        string dir = Path.Combine(Path.GetTempPath(), "rt-cfg-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        try
        {
            string path = Path.Combine(dir, "config.lua");
            File.WriteAllText(path, Sample, new UTF8Encoding(true));
            Assert.True(ModConfigFile.WriteFile(path, "ShareLogWithHost", true));
            byte[] raw = File.ReadAllBytes(path);
            Assert.True(raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF);
            Assert.True(ModConfigFile.ReadFile(path, "ShareLogWithHost"));
            Assert.Equal(Sample.Replace("= false   --", "= true   --"), Encoding.UTF8.GetString(raw, 3, raw.Length - 3));
            Assert.False(File.Exists(path + ".tmp"));
            Assert.False(ModConfigFile.WriteFile(Path.Combine(dir, "missing.lua"), "ShareLogWithHost", true));
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void The_mods_default_config_has_the_switch_off()
    {
        string repo = AppContext.BaseDirectory;
        while (!Directory.Exists(Path.Combine(repo, "Mods", "RewindTogether"))) repo = Path.GetDirectoryName(repo)!;
        string cfg = File.ReadAllText(Path.Combine(repo, "Mods", "RewindTogether", "Scripts", "config.lua"));
        Assert.False(ModConfigFile.ReadBool(cfg, "ShareLogWithHost"));
    }
}
