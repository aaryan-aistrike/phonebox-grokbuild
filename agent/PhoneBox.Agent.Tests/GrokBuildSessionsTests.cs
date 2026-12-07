using System.Text.Json;
using Microsoft.Extensions.Logging.Abstractions;
using PhoneBox.Agent;
using Xunit;

public sealed class GrokBuildSessionsTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "pb-grokbuild-" + Guid.NewGuid());
    private readonly SessionMonitor _monitor = new(NullLogger<SessionMonitor>.Instance);

    public void Dispose() { try { Directory.Delete(_root, true); } catch { } }

    private string Session(string id, string json, DateTime write)
    {
        var dir = Path.Combine(_root, id);
        Directory.CreateDirectory(dir);
        var meta = Path.Combine(dir, "meta.json");
        File.WriteAllText(meta, json);
        File.SetLastWriteTimeUtc(meta, write);
        return dir;
    }

    [Fact]
    public void ReadsRecentSessionWithTitleAndProject()
    {
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        Session("00000000-0000-4000-8000-000000000001", $$"""
            {"schemaVersion":1,"sessionId":"00000000-0000-4000-8000-000000000001","origin":"local",
             "createdAtMs":{{now - 600_000}},"updatedAtMs":{{now - 120_000}},"title":"Fix the login form",
             "isArchived":false,"workspacePaths":["/Users/test/code/sample-app"],"latestRootBlobIdHex":"ab"}
            """, DateTime.UtcNow.AddMinutes(-2));

        var s = Assert.Single(_monitor.ReadGrokBuild(_root));
        Assert.Equal("cursor", s.Tool);
        Assert.Equal("sample-app", s.Project);
        Assert.Equal("idle", s.Status);
        Assert.Equal("cursor:00000000-0000-4000-8000-000000000001", s.Id);
        Assert.Equal("Fix the login form", s.Title);
    }

    [Fact]
    public void FreshWriteIsBusy_NoWorkspaceFallsBack()
    {
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var dir = Session("a1", $$"""{"sessionId":"a1b2c3","updatedAtMs":{{now}},"isArchived":false,"workspacePaths":[]}""", DateTime.UtcNow);
        File.WriteAllText(Path.Combine(dir, "session.sqlite"), "x"); // written just now
        var s = Assert.Single(_monitor.ReadGrokBuild(_root));
        Assert.Equal("busy", s.Status);
        Assert.Equal("Grok Build", s.Project);
        Assert.Null(s.Title);
    }

    [Fact]
    public void SkipsArchivedOldAndShmOnlyActivity()
    {
        var old = DateTime.UtcNow.AddDays(-2);
        var oldMs = new DateTimeOffset(old).ToUnixTimeMilliseconds();
        Session("archived", """{"sessionId":"archived","isArchived":true}""", DateTime.UtcNow);
        var dir = Session("old", $$"""{"sessionId":"old","updatedAtMs":{{oldMs}},"isArchived":false}""", old);
        // the daemon touches every -shm at start-up: that must not count as activity
        File.WriteAllText(Path.Combine(dir, "session.sqlite-shm"), "x");
        var db = Path.Combine(dir, "session.sqlite");
        File.WriteAllText(db, "x");
        File.SetLastWriteTimeUtc(db, old);
        Assert.Empty(_monitor.ReadGrokBuild(_root));
    }

    [Fact]
    public void BatchTouchedFilesDoNotRevive_OldChat()
    {
        // the app rewrote meta.json and the database at start-up, but the chat itself was last used two days ago
        var oldMs = DateTimeOffset.UtcNow.AddDays(-2).ToUnixTimeMilliseconds();
        var dir = Session("touched", $$"""{"sessionId":"touched","updatedAtMs":{{oldMs}},"isArchived":false}""", DateTime.UtcNow.AddMinutes(-5));
        var db = Path.Combine(dir, "session.sqlite");
        File.WriteAllText(db, "x");
        File.SetLastWriteTimeUtc(db, DateTime.UtcNow.AddMinutes(-5));
        Assert.Empty(_monitor.ReadGrokBuild(_root));
    }

    [Fact]
    public void KeepsOnlyTheLatest25()
    {
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        for (var i = 0; i < 27; i++)
            Session("s" + i, $$"""{"sessionId":"s{{i:00}}","updatedAtMs":{{now - (i + 1) * 60_000}},"isArchived":false}""", DateTime.UtcNow);
        var list = _monitor.ReadGrokBuild(_root).ToList();
        Assert.Equal(25, list.Count);
        Assert.Equal("cursor:s00", list[0].Id);
        Assert.DoesNotContain(list, s => s.Id is "cursor:s25" or "cursor:s26");
    }

    [Fact]
    public void ShowsChatsFromEarlierToday()
    {
        var tenHoursAgo = DateTimeOffset.UtcNow.AddHours(-10).ToUnixTimeMilliseconds();
        Session("morning", $$"""{"sessionId":"morning","updatedAtMs":{{tenHoursAgo}},"isArchived":false}""", DateTime.UtcNow.AddHours(-10));
        Assert.Single(_monitor.ReadGrokBuild(_root));
    }

    [Fact]
    public void MissingRootYieldsNothing() =>
        Assert.Empty(_monitor.ReadGrokBuild(Path.Combine(_root, "nope")));
}

public sealed class CursorLabelTests
{
    [Fact]
    public void CursorModelsLimitIsNotLabelledCursorTwice()
    {
        var p = Assert.Single(PhoneBox.Agent.CodexBar.Parse("""
            [{"provider":"cursor","rateWindowLabels":{"primary":"Total","secondary":"Cursor","tertiary":"Third Party"},
              "usage":{"primary":{"usedPercent":48,"windowMinutes":43200},"secondary":{"usedPercent":38,"windowMinutes":43200},
                       "tertiary":{"usedPercent":100,"windowMinutes":43200}}}]
            """));
        Assert.Equal(new[] { "Total", "Models", "Third Party" }, p.Limits.Select(l => l.Label).ToArray());
    }
}
