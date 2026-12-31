using System.Text.Json.Serialization;

namespace Harness.Core;

public record RunSummary(
    [property: JsonRequired] string Id,
    [property: JsonRequired] string AgentId,
    [property: JsonRequired] string Repo,
    [property: JsonRequired] string State)
{
    public bool IsActive => State is "queued" or "starting" or "running";
}

public sealed record RunInfo(
    string Id,
    string AgentId,
    string Repo,
    string State,
    [property: JsonRequired] string Prompt,
    string? MemberId,
    string? Model,
    string? Branch,
    string? Reason,
    [property: JsonRequired] long CreatedAt,
    long? StartedAt,
    long? EndedAt,
    [property: JsonRequired] long InputTokens,
    [property: JsonRequired] long OutputTokens) : RunSummary(Id, AgentId, Repo, State);

public sealed record RunEvent(
    [property: JsonRequired] long RowId,
    [property: JsonRequired] long Ts,
    [property: JsonRequired] string Kind,
    string? ToolName,
    string? Command,
    long? ExitCode,
    string? GuardLayer,
    string? GuardVerdict,
    string? GuardRule,
    string? Body);

public sealed record RunDetail(
    [property: JsonRequired] RunInfo Run,
    [property: JsonRequired] RunEvent[] Events);

public sealed record RunModel(
    [property: JsonRequired] string Id,
    [property: JsonRequired] string Name);

public sealed record RunAgent(
    [property: JsonRequired] string Id,
    [property: JsonRequired] string Name,
    [property: JsonRequired] bool Installed,
    [property: JsonRequired] bool Enabled,
    [property: JsonRequired] RunModel[] Models);

public sealed partial class ApiClient
{
    public async Task<IReadOnlyList<RunAgent>> ListRunAgentsAsync(CancellationToken ct = default)
    {
        var agents = Decode<RunAgent[]>(await GetAsync("/api/agents", ct));
        if (agents.Any(agent => agent is null || string.IsNullOrWhiteSpace(agent.Id) ||
            string.IsNullOrWhiteSpace(agent.Name) || agent.Models is null ||
            agent.Models.Any(model => model is null || string.IsNullOrWhiteSpace(model.Id) ||
                string.IsNullOrWhiteSpace(model.Name))) ||
            agents.Select(agent => agent.Id).Distinct(StringComparer.Ordinal).Count() != agents.Length)
            throw InvalidReply("run agent list");
        return agents;
    }

    public async Task<string> StartRunAsync(string agentId, string repo, string prompt, string? model = null,
        CancellationToken ct = default)
    {
        object body = model is null ? new { agentId, repo, prompt } : new { agentId, repo, prompt, model };
        var receipt = Decode<RunStartReceipt>(await SendAsync(HttpMethod.Post, "/api/runs", body, ct));
        if (!ValidRunId(receipt.Id))
            throw InvalidReply("run creation receipt");
        return receipt.Id;
    }

    public async Task<IReadOnlyList<RunSummary>> ListRunsAsync(CancellationToken ct = default)
    {
        var runs = Decode<RunSummary[]>(await GetAsync("/api/runs", ct));
        if (runs.Any(run => !ValidRun(run)) ||
            runs.Select(run => run.Id).Distinct(StringComparer.Ordinal).Count() != runs.Length)
            throw InvalidReply("run list");
        return runs;
    }

    public async Task<RunDetail> GetRunDetailAsync(string id, CancellationToken ct = default)
    {
        var detail = Decode<RunDetail>(await GetAsync($"/api/runs/{Segment(id)}", ct));
        if (!ValidRun(detail.Run) || detail.Run.Id != id || detail.Run.Prompt is null ||
            !ValidRunTime(detail.Run.CreatedAt) || !ValidRunTime(detail.Run.StartedAt) ||
            !ValidRunTime(detail.Run.EndedAt) || detail.Run.InputTokens < 0 || detail.Run.OutputTokens < 0 ||
            detail.Events is null || detail.Events.Any(entry => entry is null || entry.RowId <= 0 ||
                string.IsNullOrWhiteSpace(entry.Kind) || !ValidRunTime(entry.Ts)))
            throw InvalidReply("run detail");
        return detail;
    }

    public async Task CancelRunAsync(string id, CancellationToken ct = default)
    {
        var receipt = Decode<RunCancellationReceipt>(await SendAsync(HttpMethod.Post, $"/api/runs/{Segment(id)}/kill", null, ct));
        if (!receipt.Ok)
            throw InvalidReply("run cancellation receipt");
    }

    sealed record RunStartReceipt([property: JsonRequired] string Id);
    sealed record RunCancellationReceipt([property: JsonRequired] bool Ok);

    static bool ValidRun(RunSummary? run) => run is not null && ValidRunId(run.Id) &&
        !string.IsNullOrWhiteSpace(run.AgentId) && !string.IsNullOrWhiteSpace(run.Repo) &&
        !string.IsNullOrWhiteSpace(run.State);

    static bool ValidRunId(string? id) => !string.IsNullOrWhiteSpace(id) && id is not ("." or "..") &&
        !id.Any(c => char.IsControl(c) || c is '/' or '\\');

    static bool ValidRunTime(long? timestamp) => timestamp is null ||
        timestamp >= DateTimeOffset.MinValue.ToUnixTimeMilliseconds() &&
        timestamp <= DateTimeOffset.MaxValue.ToUnixTimeMilliseconds();
}
