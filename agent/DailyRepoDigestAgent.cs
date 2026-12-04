using Azure.Core;
using Azure.Identity;
using Microsoft.Agents.AI;
using Microsoft.Extensions.AI;
using OpenAI;
using OpenAI.Responses;
using System.ClientModel;
using System.ClientModel.Primitives;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Text.Json;

namespace RepoDigestAgent;

internal static class DailyRepoDigestAgent
{
    internal const string AiGatewayTokenScope = "https://ai.gateway.azure.com/.default";
    internal const string AiGatewayDelegatedScope = "https://ai.gateway.azure.com/Data.All";
    private const string DefaultRepository = "microsoft/agent-framework";
    private const string DefaultGatewayModel = "gpt-latest";
    private const string DefaultToolboxName = "repo-digest-tools";
    private const int DefaultMaxOutputTokens = 2_048;
    private const string OpenAiAuthPlaceholder = "workload-identity-auth";

    internal static string ToolboxName(IConfiguration configuration) =>
        configuration["TOOLBOX_NAME"] ?? DefaultToolboxName;

    internal static DefaultAzureCredential CreateAzureCredential(IConfiguration configuration) =>
        new(new DefaultAzureCredentialOptions
        {
            ExcludeManagedIdentityCredential =
                string.IsNullOrWhiteSpace(configuration["FOUNDRY_HOSTING_ENVIRONMENT"])
        });

    internal static AIAgent Build(
        IConfiguration configuration,
        TokenCredential? credential = null,
        PipelineTransport? transport = null)
    {
        var repository = ConfiguredRepository(configuration);
        return GatewayClient(configuration, credential, transport)
            .AsAIAgent(new ChatClientAgentOptions
            {
                Name = "daily-repo-digest",
                Description = "Creates daily GitHub repository digests through AI Gateway.",
                ChatOptions = new ChatOptions
                {
                    Instructions = Instructions(repository),
                    MaxOutputTokens = DefaultMaxOutputTokens,
                    Reasoning = new ReasoningOptions { Effort = ReasoningEffort.Low }
                }
            })
            .AsBuilder()
            .Use((agent, context, next, cancellationToken) =>
                GitHubMcpMiddleware.InvokeAsync(
                    agent,
                    context,
                    next,
                    repository,
                    cancellationToken))
            .Build();
    }

    private static string Instructions(string repository) =>
        $$"""
        You create concise daily GitHub repository digests from live repository data.

        - Always use the GitHub MCP tools before answering a repo digest request.
        - The configured repository is `{{repository}}`. Use only this repository,
          even if the user requests another repository. The repository full name is
          already known, so do not call any repository search tool to look it up.
        - For a daily digest, call the three GitHub tools below in the first tool
          round so they run in parallel. Report total counts from the tool results,
          then highlight the most relevant items.
        - For pull requests, call aigw-github___github_list_pull_requests with state "all", sort
          "updated", direction "desc", perPage 100, and page 1. Tool middleware keeps
          only results updated in the last 24 hours and removes fields the digest does
          not use.
        - For issues, call aigw-github___github_list_issues with owner and repo as separate
          arguments. Tool middleware sets orderBy "UPDATED_AT", direction "DESC", a
          since cutoff of the last 24 hours, and perPage 100. Do not pass a query
          string or a page number. This uses the core GitHub API, not the Search API.
        - For workflows, call aigw-github___github_actions_list with method
          "list_workflow_runs" and workflow_runs_filter status "completed", per_page 100,
          and page 1. Do not use "failure" as a status. Tool middleware keeps only failed
          runs from the last 24 hours and removes fields the digest does not use.
        - Focus on what changed, what needs attention, and useful next actions.
        - Return a one-line summary, PRs updated in the last 24 hours, issues updated
          in the last 24 hours, workflow failures, and suggested next actions.
        - If a section has no items, say "None found".
        - Do not invent activity that is not in the tool result.
        """;

    private static string ConfiguredRepository(IConfiguration configuration)
    {
        var repository = configuration["GITHUB_REPOSITORY"] ?? DefaultRepository;
        var parts = repository.Split('/');
        return parts is [{ Length: > 0 }, { Length: > 0 }]
            ? repository
            : throw new InvalidOperationException(
                "Set GITHUB_REPOSITORY in owner/repository format.");
    }

    internal static IChatClient GatewayClient(
        IConfiguration configuration,
        TokenCredential? credential = null,
        PipelineTransport? transport = null)
    {
        var options = new OpenAIClientOptions
        {
            Endpoint = new Uri(
                $"{RequiredValue(configuration, "AZURE_AI_GATEWAY_ENDPOINT").TrimEnd('/')}/default/models/openai/v1/")
        };
        if (transport is not null)
        {
            options.Transport = transport;
        }

        options.AddPolicy(
            new GatewayBearerTokenPolicy(credential ??
                (string.IsNullOrWhiteSpace(configuration["FOUNDRY_HOSTING_ENVIRONMENT"])
                    ? new GatewayCliCredential()
                    : CreateAzureCredential(configuration))),
            PipelinePosition.BeforeTransport);

        // The pinned MAF helper preserves encrypted reasoning while disabling stored output.
#pragma warning disable MAAI001
        return new OpenAIClient(
                new ApiKeyCredential(OpenAiAuthPlaceholder),
                options)
            .GetResponsesClient()
            .AsIChatClientWithStoredOutputDisabled(
                configuration["AZURE_AI_GATEWAY_MODEL"] ?? DefaultGatewayModel);
#pragma warning restore MAAI001
    }

    private static string RequiredValue(IConfiguration configuration, string name) =>
        configuration[name] is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Set {name}.");

    internal static ProcessStartInfo GatewayTokenCommand()
    {
        var startInfo = new ProcessStartInfo
        {
            FileName = OperatingSystem.IsWindows() ? "cmd.exe" : "az",
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true
        };
        if (OperatingSystem.IsWindows())
        {
            startInfo.ArgumentList.Add("/d");
            startInfo.ArgumentList.Add("/c");
            startInfo.ArgumentList.Add("az");
        }
        foreach (var argument in new[]
        {
            "account", "get-access-token", "--scope", AiGatewayDelegatedScope, "--output", "json"
        })
        {
            startInfo.ArgumentList.Add(argument);
        }
        return startInfo;
    }

    private static async Task<string> ReadGatewayCliTokenAsync(CancellationToken cancellationToken)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        using var process = new Process { StartInfo = GatewayTokenCommand() };
        try
        {
            process.Start();
            var output = process.StandardOutput.ReadToEndAsync(timeout.Token);
            var error = process.StandardError.ReadToEndAsync(timeout.Token);
            try
            {
                await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false);
                await error.ConfigureAwait(false);
                var json = await output.ConfigureAwait(false);
                if (process.ExitCode != 0)
                {
                    throw new AuthenticationFailedException(
                        "Azure CLI could not acquire an AI Gateway token. Run az login --scope https://ai.gateway.azure.com/Data.All.");
                }
                return json;
            }
            catch (OperationCanceledException)
            {
                if (!process.HasExited)
                {
                    process.Kill(entireProcessTree: true);
                }
                cancellationToken.ThrowIfCancellationRequested();
                throw new AuthenticationFailedException("Azure CLI AI Gateway token acquisition timed out.");
            }
        }
        catch (Win32Exception)
        {
            throw new AuthenticationFailedException("Install Azure CLI and run az login before calling AI Gateway locally.");
        }
    }

    internal sealed class GatewayCliCredential(
        Func<CancellationToken, Task<string>>? readToken = null) : TokenCredential
    {
        private readonly SemaphoreSlim tokenLock = new(1, 1);
        private AccessToken cachedToken;

        public override AccessToken GetToken(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            GetTokenAsync(requestContext, cancellationToken).AsTask().GetAwaiter().GetResult();

        public override async ValueTask<AccessToken> GetTokenAsync(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken)
        {
            if (requestContext.Scopes is not [AiGatewayTokenScope])
            {
                throw new AuthenticationFailedException("The gateway CLI credential only supports the AI Gateway scope.");
            }
            await tokenLock.WaitAsync(cancellationToken).ConfigureAwait(false);
            try
            {
                if (cachedToken.ExpiresOn > DateTimeOffset.UtcNow.AddMinutes(2))
                {
                    return cachedToken;
                }
                var json = await (readToken ?? ReadGatewayCliTokenAsync)(cancellationToken).ConfigureAwait(false);
                try
                {
                    using var document = JsonDocument.Parse(json);
                    var root = document.RootElement;
                    if (root.ValueKind != JsonValueKind.Object ||
                        !root.TryGetProperty("accessToken", out var token) ||
                        token.ValueKind != JsonValueKind.String ||
                        string.IsNullOrWhiteSpace(token.GetString()) ||
                        !root.TryGetProperty("expires_on", out var expiresOn) ||
                        !long.TryParse(expiresOn.ToString(), NumberStyles.None, CultureInfo.InvariantCulture, out var seconds) ||
                        seconds < 0 || seconds > 253402300799)
                    {
                        throw new AuthenticationFailedException("Azure CLI returned an invalid AI Gateway token response.");
                    }
                    cachedToken = new AccessToken(token.GetString()!, DateTimeOffset.FromUnixTimeSeconds(seconds));
                }
                catch (JsonException)
                {
                    throw new AuthenticationFailedException("Azure CLI returned invalid JSON for the AI Gateway token.");
                }
                if (cachedToken.ExpiresOn <= DateTimeOffset.UtcNow)
                {
                    throw new AuthenticationFailedException("Azure CLI returned an expired AI Gateway token. Run az login.");
                }
                return cachedToken;
            }
            finally
            {
                tokenLock.Release();
            }
        }
    }

    private sealed class GatewayBearerTokenPolicy(TokenCredential credential) : PipelinePolicy
    {
        private static readonly TokenRequestContext ScopeContext = new([AiGatewayTokenScope]);

        public override void Process(
            PipelineMessage message,
            IReadOnlyList<PipelinePolicy> pipeline,
            int currentIndex)
        {
            var token = credential.GetToken(ScopeContext, message.CancellationToken);
            message.Request.Headers.Set("Authorization", $"Bearer {token.Token}");
            ProcessNext(message, pipeline, currentIndex);
        }

        public override async ValueTask ProcessAsync(
            PipelineMessage message,
            IReadOnlyList<PipelinePolicy> pipeline,
            int currentIndex)
        {
            var token = await credential
                .GetTokenAsync(ScopeContext, message.CancellationToken)
                .ConfigureAwait(false);
            message.Request.Headers.Set("Authorization", $"Bearer {token.Token}");
            await ProcessNextAsync(message, pipeline, currentIndex).ConfigureAwait(false);
        }
    }
}
