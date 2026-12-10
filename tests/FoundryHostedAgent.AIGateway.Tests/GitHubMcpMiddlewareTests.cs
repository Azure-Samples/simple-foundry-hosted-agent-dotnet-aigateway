using System.ClientModel.Primitives;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Azure.Core;
using Microsoft.Extensions.AI;
using Microsoft.Extensions.Configuration;
using Xunit;

using RepoDigestAgent;

namespace FoundryHostedAgent.AIGateway.Tests;

public sealed class GitHubMcpMiddlewareTests
{
    private static readonly DateTimeOffset Cutoff =
        new(2026, 7, 19, 16, 0, 0, TimeSpan.Zero);

    [Fact]
    public void NormalizesToolArguments()
    {
        var cases = new[]
        {
            (
                "github_list_pull_requests",
                new Dictionary<string, object?> { ["state"] = "open", ["page"] = 8 },
                new Dictionary<string, object?>
                {
                    ["owner"] = "microsoft",
                    ["repo"] = "agent-framework",
                    ["state"] = "all",
                    ["sort"] = "updated",
                    ["direction"] = "desc",
                    ["perPage"] = 100,
                    ["page"] = 1
                }),
            (
                "github_list_issues",
                new Dictionary<string, object?>
                {
                    ["owner"] = "microsoft",
                    ["repo"] = "agent-framework",
                    ["query"] = "is:issue",
                    ["page"] = 8
                },
                new Dictionary<string, object?>
                {
                    ["owner"] = "microsoft",
                    ["repo"] = "agent-framework",
                    ["orderBy"] = "UPDATED_AT",
                    ["direction"] = "DESC",
                    ["since"] = "2026-07-19T16:00:00Z",
                    ["perPage"] = 100
                })
        };

        foreach (var (toolName, arguments, expected) in cases)
        {
            GitHubMcpMiddleware.NormalizeArguments(
                toolName,
                arguments,
                "microsoft/agent-framework",
                Cutoff);
            Assert.Equal(expected, arguments);
        }
    }

    [Fact]
    public void NormalizesWorkflowArgumentsAndPreservesBranch()
    {
        var arguments = new Dictionary<string, object?>
        {
            ["method"] = "get_workflow_run",
            ["workflow_runs_filter"] = new Dictionary<string, object?> { ["branch"] = "main" }
        };

        GitHubMcpMiddleware.NormalizeArguments(
            "github_actions_list",
            arguments,
            "microsoft/agent-framework",
            Cutoff);

        Assert.Equal("list_workflow_runs", arguments["method"]);
        Assert.Equal("microsoft", arguments["owner"]);
        Assert.Equal("agent-framework", arguments["repo"]);
        Assert.Equal(100, arguments["per_page"]);
        Assert.Equal(1, arguments["page"]);
        var filter = Assert.IsType<Dictionary<string, object?>>(arguments["workflow_runs_filter"]);
        Assert.Equal("main", filter["branch"]);
        Assert.Equal("completed", filter["status"]);
    }

    [Fact]
    public void FiltersAndCompactsPullRequests()
    {
        var payload = JsonNode.Parse(
            """
            [
              {
                "number": 2,
                "title": "Recent",
                "state": "open",
                "updated_at": "2026-07-20T12:00:00Z",
                "html_url": "https://github.com/microsoft/agent-framework/pull/2",
                "body": "large body",
                "user": {"login": "octocat"},
                "labels": [{"name": "bug"}]
              },
              {
                "number": 1,
                "title": "Old",
                "updated_at": "2026-07-18T12:00:00Z"
              }
            ]
            """)!;

        var compact = GitHubMcpMiddleware.CompactPayload(
            "github_list_pull_requests",
            payload,
            Cutoff);

        Assert.Equal(1, compact["returned_count"]!.GetValue<int>());
        var item = compact["pull_requests"]![0]!.AsObject();
        Assert.Equal("octocat", item["author"]!.GetValue<string>());
        Assert.Equal("bug", item["labels"]![0]!.GetValue<string>());
        Assert.False(item.ContainsKey("body"));
    }

    [Fact]
    public void CompactsIssueFields()
    {
        var payload = JsonNode.Parse(
            """
            {
              "totalCount": 1,
              "pageInfo": {"hasNextPage": false},
              "issues": [
                {
                  "number": 3,
                  "title": "Issue",
                  "state": "open",
                  "updated_at": "2026-07-20T12:00:00Z",
                  "body": "large body",
                  "user": {"login": "octocat"},
                  "labels": ["help wanted"]
                },
                {
                  "number": 1,
                  "title": "Old",
                  "updated_at": "2026-07-18T12:00:00Z"
                }
              ]
            }
            """)!;

        var compact = GitHubMcpMiddleware.CompactPayload(
            "github_list_issues",
            payload,
            Cutoff);

        Assert.Equal(1, compact["total_count"]!.GetValue<int>());
        Assert.Equal(1, compact["returned_count"]!.GetValue<int>());
        var item = compact["issues"]![0]!.AsObject();
        Assert.Equal("octocat", item["author"]!.GetValue<string>());
        Assert.Equal("help wanted", item["labels"]![0]!.GetValue<string>());
        Assert.False(item.ContainsKey("body"));
    }

    [Fact]
    public void KeepsOnlyRecentFailedWorkflows()
    {
        var payload = JsonNode.Parse(
            """
            {
              "workflow_runs": [
                {
                  "id": 3,
                  "name": "CI",
                  "conclusion": "failure",
                  "updated_at": "2026-07-20T12:00:00Z",
                  "html_url": "https://github.com/example/actions/runs/3",
                  "actor": {"login": "octocat"},
                  "head_commit": {"message": "large nested object"}
                },
                {
                  "id": 2,
                  "name": "CI",
                  "conclusion": "success",
                  "updated_at": "2026-07-20T12:00:00Z"
                },
                {
                  "id": 1,
                  "name": "CI",
                  "conclusion": "failure",
                  "updated_at": "2026-07-18T12:00:00Z"
                }
              ]
            }
            """)!;

        var compact = GitHubMcpMiddleware.CompactPayload(
            "github_actions_list",
            payload,
            Cutoff);

        Assert.Equal(1, compact["returned_count"]!.GetValue<int>());
        var item = compact["workflow_runs"]![0]!.AsObject();
        Assert.Equal("octocat", item["actor"]!.GetValue<string>());
        Assert.False(item.ContainsKey("head_commit"));
    }

    [Fact]
    public void PreservesNonJsonToolErrors()
    {
        const string text = "GitHub MCP returned an error";
        Assert.Equal(
            text,
            GitHubMcpMiddleware.CompactText("github_list_issues", text, Cutoff));
    }

    [Fact]
    public void CompactsSerializedMcpEnvelopeWithoutDroppingMetadata()
    {
        var payload = new JsonArray(new JsonObject
        {
            ["number"] = 4,
            ["title"] = "Recent PR",
            ["updated_at"] = "2026-07-20T12:00:00Z",
            ["body"] = new string('x', 100_000)
        });
        var envelope = new JsonObject
        {
            ["_meta"] = new JsonObject { ["ifc"] = "public" },
            ["content"] = new JsonArray(new JsonObject
            {
                ["type"] = "text",
                ["text"] = payload.ToJsonString(),
                ["annotations"] = new JsonObject { ["audience"] = new JsonArray("assistant") }
            })
        };
        var result = JsonSerializer.SerializeToElement(envelope);
        var compact = Assert.IsType<JsonElement>(
            GitHubMcpMiddleware.CompactResult("github_list_pull_requests", result, Cutoff));
        Assert.True(compact.GetRawText().Length < 2_000);
        Assert.Equal("public", compact.GetProperty("_meta").GetProperty("ifc").GetString());
        var block = compact.GetProperty("content")[0];
        Assert.Equal("assistant", block.GetProperty("annotations").GetProperty("audience")[0].GetString());
        using var normalized = JsonDocument.Parse(block.GetProperty("text").GetString()!);
        Assert.Equal(1, normalized.RootElement.GetProperty("returned_count").GetInt32());
        Assert.False(normalized.RootElement.GetProperty("pull_requests")[0].TryGetProperty("body", out _));
    }

    [Fact]
    public void PreservesMcpErrorEnvelope()
    {
        const string envelope = """{"isError":true,"content":[{"type":"text","text":"GitHub denied access"}],"_meta":{"ifc":"public"}}""";
        Assert.Equal(envelope, GitHubMcpMiddleware.CompactText("github_list_issues", envelope, Cutoff));
    }

    [Fact]
    public void PreservesTextContentMetadata()
    {
        var content = new TextContent(
            """
            {
              "totalCount": 1,
              "issues": [{"number": 4, "title": "Issue", "body": "large body"}]
            }
            """)
        {
            AdditionalProperties = new AdditionalPropertiesDictionary
            {
                ["_meta"] = new Dictionary<string, object?> { ["ifc"] = "public" }
            }
        };

        var compact = Assert.IsType<TextContent>(
            GitHubMcpMiddleware.CompactResult("github_list_issues", content, Cutoff));

        Assert.Same(content.AdditionalProperties, compact.AdditionalProperties);
        Assert.DoesNotContain("large body", compact.Text, StringComparison.Ordinal);
    }

    [Fact]
    public async Task AgentUsesStatelessResponsesForReasoningModelToolCompatibility()
    {
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["AZURE_AI_GATEWAY_ENDPOINT"] = "https://aigw.example.com/"
            })
            .Build();
        var handler = new RecordingHttpMessageHandler();
        var agent = DailyRepoDigestAgent.Build(configuration, new RecordingTokenCredential("entra-token"),
            new HttpClientPipelineTransport(new HttpClient(handler)));
        await agent.RunAsync("hello", cancellationToken: TestContext.Current.CancellationToken);
        using var request = JsonDocument.Parse(handler.RequestBody!);
        Assert.EndsWith("/default/models/openai/v1/responses", handler.RequestUri);
        Assert.False(request.RootElement.GetProperty("store").GetBoolean());
        Assert.Equal("low", request.RootElement.GetProperty("reasoning").GetProperty("effort").GetString());
    }

    [Fact]
    public async Task AgentStreamsResponsesThroughGateway()
    {
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["AZURE_AI_GATEWAY_ENDPOINT"] = "https://aigw.example.com/"
            })
            .Build();
        var handler = new RecordingHttpMessageHandler(streamResponse: true);
        var agent = DailyRepoDigestAgent.Build(configuration, new RecordingTokenCredential("entra-token"),
            new HttpClientPipelineTransport(new HttpClient(handler)));
        var text = new StringBuilder();

        await foreach (var update in agent.RunStreamingAsync(
            "hello", cancellationToken: TestContext.Current.CancellationToken))
        {
            text.Append(update.Text);
        }

        Assert.Equal("ok", text.ToString());
        using var request = JsonDocument.Parse(handler.RequestBody!);
        Assert.True(request.RootElement.GetProperty("stream").GetBoolean());
        Assert.False(request.RootElement.GetProperty("store").GetBoolean());
        Assert.Equal("Bearer entra-token", handler.AuthorizationHeader);
    }

    [Fact]
    public async Task GatewayClientUsesBearerToken()
    {
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["AZURE_AI_GATEWAY_ENDPOINT"] = "https://aigw.example.com/"
            })
            .Build();
        var credential = new RecordingTokenCredential("entra-token-123");
        var handler = new RecordingHttpMessageHandler();
        var transport = new HttpClientPipelineTransport(new HttpClient(handler));

        var client = DailyRepoDigestAgent.GatewayClient(configuration, credential, transport);
        await client.GetResponseAsync("hello", cancellationToken: TestContext.Current.CancellationToken);

        Assert.Equal(["https://ai.gateway.azure.com/.default"], credential.RequestedScopes);
        Assert.Equal("Bearer entra-token-123", handler.AuthorizationHeader);
        Assert.Null(handler.ApiKeyHeader);
    }

    [Fact]
    public async Task GatewayClientIgnoresLegacyApiKeyAndUsesBearerToken()
    {
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["AZURE_AI_GATEWAY_ENDPOINT"] = "https://aigw.example.com/",
                ["AZURE_AI_GATEWAY_API_KEY"] = "gateway-secret"
            })
            .Build();
        var handler = new RecordingHttpMessageHandler();
        var transport = new HttpClientPipelineTransport(new HttpClient(handler));

        var client = DailyRepoDigestAgent.GatewayClient(
            configuration, new RecordingTokenCredential("entra-token"), transport);
        await client.GetResponseAsync("hello", cancellationToken: TestContext.Current.CancellationToken);

        Assert.Null(handler.ApiKeyHeader);
        Assert.Equal("Bearer entra-token", handler.AuthorizationHeader);
    }

    [Fact]
    public void GatewayCliCommandUsesExplicitDelegatedScope()
    {
        var command = DailyRepoDigestAgent.GatewayTokenCommand();
        Assert.Contains("--scope", command.ArgumentList);
        Assert.Contains("https://ai.gateway.azure.com/Data.All", command.ArgumentList);
        Assert.DoesNotContain("--resource", command.ArgumentList);
        Assert.False(command.UseShellExecute);
    }

    [Fact]
    public async Task GatewayCliCredentialCachesTokenAcrossSyncAndAsyncRequests()
    {
        var calls = 0;
        var credential = new DailyRepoDigestAgent.GatewayCliCredential(_ =>
        {
            calls++;
            return Task.FromResult(
                $$"""{"accessToken":"delegated-token","expires_on":{{DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds()}}}""");
        });
        var context = new TokenRequestContext([DailyRepoDigestAgent.AiGatewayTokenScope]);
        var token = await credential.GetTokenAsync(context, TestContext.Current.CancellationToken);
        Assert.Equal("delegated-token", token.Token);
        Assert.Equal(token, credential.GetToken(context, TestContext.Current.CancellationToken));
        Assert.Equal(1, calls);
    }

    [Fact]
    public async Task GatewayCliCredentialRefreshesTokenNearExpiry()
    {
        var calls = 0;
        var credential = new DailyRepoDigestAgent.GatewayCliCredential(_ =>
        {
            calls++;
            var expiresOn = DateTimeOffset.UtcNow.AddSeconds(calls == 1 ? 30 : 3600);
            return Task.FromResult(
                $$"""{"accessToken":"token-{{calls}}","expires_on":"{{expiresOn.ToUnixTimeSeconds()}}"}""");
        });
        var context = new TokenRequestContext([DailyRepoDigestAgent.AiGatewayTokenScope]);
        var first = await credential.GetTokenAsync(context, TestContext.Current.CancellationToken);
        var refreshed = await credential.GetTokenAsync(context, TestContext.Current.CancellationToken);
        Assert.Equal("token-1", first.Token);
        Assert.Equal("token-2", refreshed.Token);
        Assert.Equal(2, calls);
    }

    [Theory]
    [InlineData("{}")]
    [InlineData("[]")]
    [InlineData("not-json")]
    [InlineData("""{"accessToken":"secret","expires_on":0}""")]
    [InlineData("""{"accessToken":"secret","expires_on":"invalid"}""")]
    [InlineData("""{"accessToken":"secret","expires_on":9999999999999999}""")]
    public async Task GatewayCliCredentialRejectsInvalidOrExpiredResponses(string json)
    {
        var credential = new DailyRepoDigestAgent.GatewayCliCredential(_ => Task.FromResult(json));
        var error = await Assert.ThrowsAsync<Azure.Identity.AuthenticationFailedException>(async () =>
            await credential.GetTokenAsync(new TokenRequestContext([DailyRepoDigestAgent.AiGatewayTokenScope]), TestContext.Current.CancellationToken));
        Assert.DoesNotContain("secret", error.ToString());
    }

    [Fact]
    public async Task GatewayCliCredentialDoesNotServeFoundryScopesOrHideCancellation()
    {
        var credential = new DailyRepoDigestAgent.GatewayCliCredential(_ =>
            throw new InvalidOperationException("The CLI must not run."));
        await Assert.ThrowsAsync<Azure.Identity.AuthenticationFailedException>(async () =>
            await credential.GetTokenAsync(new TokenRequestContext(["https://ai.azure.com/.default"]), TestContext.Current.CancellationToken));
        using var cancelled = new CancellationTokenSource();
        cancelled.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(async () =>
            await credential.GetTokenAsync(
                new TokenRequestContext([DailyRepoDigestAgent.AiGatewayTokenScope]), cancelled.Token));
    }

    private sealed class RecordingTokenCredential(string token) : TokenCredential
    {
        public string[] RequestedScopes { get; private set; } = [];

        public override AccessToken GetToken(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken)
        {
            RequestedScopes = requestContext.Scopes;
            return new AccessToken(token, DateTimeOffset.UtcNow.AddHours(1));
        }

        public override ValueTask<AccessToken> GetTokenAsync(
            TokenRequestContext requestContext,
            CancellationToken cancellationToken) =>
            ValueTask.FromResult(GetToken(requestContext, cancellationToken));
    }

    private sealed class RecordingHttpMessageHandler(bool streamResponse = false) : HttpMessageHandler
    {
        private const string ResponseJson =
            """
            {
              "id": "resp-test",
              "object": "response",
              "created_at": 1700000000,
              "status": "completed",
              "model": "gpt-latest",
              "output": [
                {
                  "type": "message",
                  "id": "msg-test",
                  "role": "assistant",
                  "status": "completed",
                  "content": [{ "type": "output_text", "text": "ok", "annotations": [] }]
                }
              ]
            }
            """;

        public string? AuthorizationHeader { get; private set; }
        public string? ApiKeyHeader { get; private set; }
        public string? RequestBody { get; private set; }
        public string? RequestUri { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            RequestBody = request.Content is null
                ? null
                : await request.Content.ReadAsStringAsync(cancellationToken);
            RequestUri = request.RequestUri?.AbsoluteUri;
            AuthorizationHeader = request.Headers.TryGetValues("Authorization", out var auth)
                ? string.Join(",", auth)
                : null;
            ApiKeyHeader = request.Headers.TryGetValues("Api-Key", out var apiKey)
                ? string.Join(",", apiKey)
                : null;
            var response = streamResponse
                ? "event: response.output_text.delta\n" +
                  "data: {\"type\":\"response.output_text.delta\",\"sequence_number\":1,\"item_id\":\"msg-test\",\"output_index\":0,\"content_index\":0,\"delta\":\"ok\"}\n\n" +
                  "event: response.completed\n" +
                  $"data: {{\"type\":\"response.completed\",\"sequence_number\":2,\"response\":{JsonNode.Parse(ResponseJson)!.ToJsonString()}}}\n\n"
                : ResponseJson;
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(response, Encoding.UTF8,
                    streamResponse ? "text/event-stream" : "application/json")
            };
        }
    }
}
