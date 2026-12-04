using Microsoft.Agents.AI;
using Microsoft.Extensions.AI;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace RepoDigestAgent;

internal static class GitHubMcpMiddleware
{
    private static readonly HashSet<string> GitHubMcpTools =
    [
        "github_actions_list",
        "github_list_issues",
        "github_list_pull_requests"
    ];

    private static readonly JsonSerializerOptions CompactJsonOptions = new(JsonSerializerDefaults.Web);

    internal static async ValueTask<object?> InvokeAsync(
        AIAgent agent,
        FunctionInvocationContext context,
        Func<FunctionInvocationContext, CancellationToken, ValueTask<object?>> next,
        string repository,
        CancellationToken cancellationToken)
    {
        _ = agent;
        var toolName = SourceToolName(context.Function.Name);
        if (!GitHubMcpTools.Contains(toolName))
        {
            return await next(context, cancellationToken).ConfigureAwait(false);
        }

        var cutoff = DateTimeOffset.UtcNow.AddDays(-1);
        NormalizeArguments(toolName, context.Arguments, repository, cutoff);

        var result = await next(context, cancellationToken).ConfigureAwait(false);
        return CompactResult(toolName, result, cutoff);
    }

    internal static string SourceToolName(string toolName)
    {
        var separator = toolName.LastIndexOf("___", StringComparison.Ordinal);
        return separator < 0 ? toolName : toolName[(separator + 3)..];
    }

    internal static void NormalizeArguments(
        string toolName,
        IDictionary<string, object?> arguments,
        string repository,
        DateTimeOffset cutoff)
    {
        var separator = repository.IndexOf('/');
        var owner = repository[..separator];
        var name = repository[(separator + 1)..];
        arguments["owner"] = owner;
        arguments["repo"] = name;

        switch (toolName)
        {
            case "github_list_pull_requests":
                arguments["state"] = "all";
                arguments["sort"] = "updated";
                arguments["direction"] = "desc";
                arguments["perPage"] = 100;
                arguments["page"] = 1;
                break;
            case "github_list_issues":
                // list_issues uses the core GitHub API (not the Search API) and
                // paginates with an `after` cursor, so it accepts neither `page`
                // nor a query string.
                arguments.Remove("page");
                arguments.Remove("query");
                arguments["orderBy"] = "UPDATED_AT";
                arguments["direction"] = "DESC";
                arguments["since"] = $"{cutoff.UtcDateTime:yyyy-MM-ddTHH:mm:ssZ}";
                arguments["perPage"] = 100;
                break;
            case "github_actions_list":
                arguments.TryGetValue("workflow_runs_filter", out var workflowRunsFilter);
                var filter = ToMutableDictionary(workflowRunsFilter);
                filter["status"] = "completed";
                arguments["method"] = "list_workflow_runs";
                arguments["workflow_runs_filter"] = filter;
                arguments["per_page"] = 100;
                arguments["page"] = 1;
                break;
        }
    }

    internal static JsonObject CompactPayload(
        string toolName,
        JsonNode payload,
        DateTimeOffset cutoff) =>
        toolName switch
        {
            "github_list_pull_requests" => CompactPullRequests(payload, cutoff),
            "github_list_issues" => CompactIssues(payload, cutoff),
            "github_actions_list" => CompactWorkflowRuns(payload, cutoff),
            _ => throw new ArgumentOutOfRangeException(nameof(toolName), toolName, "Unsupported GitHub MCP tool.")
        };

    internal static string CompactText(string toolName, string text, DateTimeOffset cutoff)
    {
        JsonNode? payload;
        try
        {
            payload = JsonNode.Parse(text);
        }
        catch (JsonException)
        {
            return text;
        }

        if (payload is null)
        {
            return text;
        }

        try
        {
            if (payload is JsonObject envelope && envelope["content"] is JsonArray content)
            {
                if (envelope["isError"] is JsonValue error && error.TryGetValue<bool>(out var isError) && isError)
                {
                    return text;
                }
                foreach (var block in content.OfType<JsonObject>())
                {
                    if (block["type"]?.GetValue<string>() == "text" &&
                        block["text"] is JsonValue value && value.TryGetValue<string>(out var blockText))
                    {
                        block["text"] = CompactText(toolName, blockText, cutoff);
                    }
                }
                if (envelope["structuredContent"] is { } structured)
                {
                    envelope["structuredContent"] = CompactPayload(toolName, structured, cutoff);
                }
                return envelope.ToJsonString(CompactJsonOptions);
            }
            return CompactPayload(toolName, payload, cutoff).ToJsonString(CompactJsonOptions);
        }
        catch (InvalidOperationException)
        {
            return text;
        }
    }

    internal static object? CompactResult(string toolName, object? result, DateTimeOffset cutoff) =>
        result switch
        {
            string text => CompactText(toolName, text, cutoff),
            TextContent content => new TextContent(CompactText(toolName, content.Text, cutoff))
            {
                AdditionalProperties = content.AdditionalProperties
            },
            JsonElement json => CompactJsonElement(toolName, json, cutoff),
            _ => result
        };

    private static JsonElement CompactJsonElement(
        string toolName,
        JsonElement json,
        DateTimeOffset cutoff)
    {
        var compact = CompactText(toolName, json.GetRawText(), cutoff);
        return JsonSerializer.Deserialize<JsonElement>(compact);
    }

    private static JsonObject CompactIssues(JsonNode payload, DateTimeOffset cutoff)
    {
        var root = RequireObject(payload, "root");
        var recent = RequireObjectArray(root["issues"], "issues")
            .Where(item => IsRecent(item["updated_at"], cutoff))
            .Select(CompactIssue)
            .ToArray();

        return new JsonObject
        {
            ["total_count"] = root["totalCount"]?.DeepClone(),
            ["returned_count"] = recent.Length,
            ["issues"] = new JsonArray(recent)
        };
    }

    private static JsonObject CompactPullRequests(JsonNode payload, DateTimeOffset cutoff)
    {
        var items = RequireObjectArray(payload, "root")
            .Where(item => IsRecent(item["updated_at"], cutoff))
            .Select(CompactPullRequest)
            .ToArray();

        return new JsonObject
        {
            ["returned_count"] = items.Length,
            ["pull_requests"] = new JsonArray(items)
        };
    }

    private static JsonObject CompactWorkflowRuns(JsonNode payload, DateTimeOffset cutoff)
    {
        var root = RequireObject(payload, "root");
        var items = RequireObjectArray(root["workflow_runs"], "workflow_runs")
            .Where(item =>
                string.Equals(item["conclusion"]?.GetValue<string>(), "failure", StringComparison.Ordinal) &&
                IsRecent(item["updated_at"] ?? item["created_at"], cutoff))
            .Select(CompactWorkflowRun)
            .ToArray();

        return new JsonObject
        {
            ["returned_count"] = items.Length,
            ["workflow_runs"] = new JsonArray(items)
        };
    }

    private static JsonObject CompactPullRequest(JsonObject item)
    {
        var compact = SelectFields(
            item,
            "number",
            "title",
            "state",
            "draft",
            "merged",
            "created_at",
            "updated_at",
            "html_url");
        compact["author"] = Login(item["user"]);
        compact["labels"] = LabelNames(item["labels"]);
        return compact;
    }

    private static JsonObject CompactIssue(JsonObject item)
    {
        var compact = SelectFields(
            item,
            "number",
            "title",
            "state",
            "state_reason",
            "comments",
            "created_at",
            "updated_at",
            "closed_at",
            "html_url");
        compact["author"] = Login(item["user"]);
        compact["labels"] = LabelNames(item["labels"]);
        return compact;
    }

    private static JsonObject CompactWorkflowRun(JsonObject item)
    {
        var compact = SelectFields(
            item,
            "id",
            "name",
            "display_title",
            "event",
            "head_branch",
            "head_sha",
            "run_number",
            "run_attempt",
            "status",
            "conclusion",
            "created_at",
            "updated_at",
            "html_url");
        compact["actor"] = Login(item["actor"]);
        return compact;
    }

    private static JsonObject SelectFields(JsonObject source, params string[] fields)
    {
        var selected = new JsonObject();
        foreach (var field in fields)
        {
            if (source.TryGetPropertyValue(field, out var value))
            {
                selected[field] = value?.DeepClone();
            }
        }

        return selected;
    }

    private static string? Login(JsonNode? value) =>
        value is JsonObject user ? user["login"]?.GetValue<string>() : null;

    private static JsonArray LabelNames(JsonNode? value)
    {
        var names = new JsonArray();
        if (value is not JsonArray labels)
        {
            return names;
        }

        // The core list_issues API returns labels as an array of strings, while
        // other endpoints return an array of objects with a `name` field.
        foreach (var label in labels)
        {
            var name = label switch
            {
                JsonValue text when text.TryGetValue(out string? labelText) => labelText,
                JsonObject obj => obj["name"]?.GetValue<string>(),
                _ => null
            };

            if (name is { } labelName)
            {
                names.Add(labelName);
            }
        }

        return names;
    }

    private static bool IsRecent(JsonNode? value, DateTimeOffset cutoff)
    {
        if (value is not JsonValue ||
            !DateTimeOffset.TryParse(value.GetValue<string>(), out var timestamp))
        {
            return true;
        }

        return timestamp >= cutoff;
    }

    private static JsonObject RequireObject(JsonNode? value, string location) =>
        value as JsonObject ??
        throw new InvalidOperationException($"Expected an object at {location}.");

    private static IReadOnlyList<JsonObject> RequireObjectArray(JsonNode? value, string location)
    {
        if (value is not JsonArray array || array.Any(item => item is not JsonObject))
        {
            throw new InvalidOperationException($"Expected a list of objects at {location}.");
        }

        return array.OfType<JsonObject>().ToArray();
    }

    private static Dictionary<string, object?> ToMutableDictionary(object? value)
    {
        if (value is IDictionary<string, object?> dictionary)
        {
            return new Dictionary<string, object?>(dictionary, StringComparer.Ordinal);
        }

        if (value is JsonElement { ValueKind: JsonValueKind.Object } json)
        {
            return json.EnumerateObject().ToDictionary(
                property => property.Name,
                property => (object?)property.Value.Clone(),
                StringComparer.Ordinal);
        }

        return new Dictionary<string, object?>(StringComparer.Ordinal);
    }
}
