using Xunit;

namespace FoundryHostedAgent.AIGateway.Tests;

public sealed class RoutineManifestTests
{
    [Fact]
    public void DailyDigestUsesGaRoutineSchema()
    {
        var lines = File.ReadAllLines(Path.Combine(AppContext.BaseDirectory, "azure.yaml"));
        Assert.Contains("        azure.ai.routines: '>=1.0.0'", lines);
        var routine = lines.SkipWhile(line => line != "    daily-repo-digest:")
            .Skip(1)
            .TakeWhile(line => string.IsNullOrWhiteSpace(line) || line.StartsWith("        ", StringComparison.Ordinal))
            .ToArray();
        Assert.Contains("            agentName: simple-foundry-hosted-agent-dotnet-aigateway", routine);
        Assert.Contains("                cronExpression: 0 9 * * *", routine);
        Assert.Contains("                timeZone: America/Los_Angeles", routine);
        Assert.DoesNotContain(routine, line =>
            line.Contains("agent_name:", StringComparison.Ordinal) ||
            line.Contains("cron_expression:", StringComparison.Ordinal) ||
            line.Contains("time_zone:", StringComparison.Ordinal));
    }
}
