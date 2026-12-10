using System.Diagnostics;
using System.Net;
using System.Text;
using Xunit;

namespace FoundryHostedAgent.AIGateway.Tests;

public sealed class StartupTests
{
    [Theory]
    [InlineData("")]
    [InlineData("hosted")]
    public async Task ApplicationStartsAndReportsReady(string hostingEnvironment)
    {
        var directory = Directory.CreateTempSubdirectory("repo-digest-startup-");
        var output = new StringBuilder();
        var listening = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var process = new Process
        {
            StartInfo = new ProcessStartInfo("dotnet")
            {
                WorkingDirectory = directory.FullName,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                Environment =
                {
                    ["AZURE_AI_GATEWAY_ENDPOINT"] = "https://gateway.example.invalid",
                    ["FOUNDRY_HOSTING_ENVIRONMENT"] = hostingEnvironment,
                    ["FOUNDRY_PROJECT_ENDPOINT"] = "https://example.services.ai.azure.com/api/projects/test",
                    ["ASPNETCORE_URLS"] = "http://127.0.0.1:0",
                    ["Logging__LogLevel__Default"] = "Information"
                }
            }
        };
        process.StartInfo.ArgumentList.Add(typeof(Program).Assembly.Location);
        void Capture(object sender, DataReceivedEventArgs args)
        {
            if (args.Data is not { } line) { return; }
            lock (output) { output.AppendLine(line); }
            const string prefix = "Now listening on: ";
            var index = line.IndexOf(prefix, StringComparison.Ordinal);
            if (index >= 0) { listening.TrySetResult(line[(index + prefix.Length)..].Trim()); }
        }
        process.OutputDataReceived += Capture;
        process.ErrorDataReceived += Capture;
        try
        {
            process.Start();
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
            timeout.CancelAfter(TimeSpan.FromSeconds(30));
            var exit = process.WaitForExitAsync(timeout.Token);
            var completed = await Task.WhenAny(listening.Task, exit);
            Assert.True(completed == listening.Task, $"Application exited before listening: {output}");
            var address = await listening.Task.WaitAsync(timeout.Token);
            using var client = new HttpClient { BaseAddress = new UriBuilder(address) { Host = "127.0.0.1" }.Uri };
            using var response = await client.GetAsync("/readiness", timeout.Token);
            Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        }
        finally
        {
            if (process.Id != 0 && !process.HasExited)
            {
                process.Kill(entireProcessTree: true);
                await process.WaitForExitAsync(TestContext.Current.CancellationToken);
            }
            directory.Delete(recursive: true);
        }
    }
}
