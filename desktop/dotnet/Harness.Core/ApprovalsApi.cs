using System.Text.Json.Serialization;

namespace Harness.Core;

public sealed record ApprovalSummary(
    [property: JsonRequired] string Id,
    [property: JsonRequired] string RunId,
    [property: JsonRequired] string Command,
    string? Reason,
    [property: JsonRequired] string Status,
    string? DecidedBy,
    [property: JsonRequired] long ExpiresAt,
    long? DecidedAt)
{
    public bool IsWaitingAt(long now) => Status == "pending" && ExpiresAt > now;
}

public sealed partial class ApiClient
{
    public async Task<IReadOnlyList<ApprovalSummary>> ListApprovalsAsync(CancellationToken ct = default)
    {
        var approvals = Decode<ApprovalSummary[]>(await GetAsync("/api/approvals", ct));
        if (approvals.Any(approval => !IsValidApproval(approval)) ||
            approvals.Select(approval => approval.Id).Distinct(StringComparer.Ordinal).Count() != approvals.Length)
            throw new ApiException(ApiErrorKind.Decoding, "The backend returned an invalid approval list.");
        return approvals;
    }

    public async Task DecideApprovalAsync(string id, bool approve, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(id) || id is "." or "..")
            throw new ArgumentException("An approval ID is required.", nameof(id));
        var path = $"/api/approvals/{Uri.EscapeDataString(id)}";
        var receipt = Decode<ApprovalSummary>(await SendAsync(HttpMethod.Post, path,
            new { decision = approve ? "approve" : "deny" }, ct));
        if (!IsValidApproval(receipt) || receipt.Id != id || receipt.Status != (approve ? "approved" : "denied"))
            throw new ApiException(ApiErrorKind.Decoding, "The backend did not confirm the requested decision.");
    }

    static bool IsValidApproval(ApprovalSummary? approval) =>
        approval is not null && !string.IsNullOrWhiteSpace(approval.Id) && approval.Id is not ("." or "..") &&
        !string.IsNullOrWhiteSpace(approval.RunId) && approval.Command is not null &&
        approval.Status is "pending" or "approved" or "denied" or "expired" &&
        ValidApprovalTime(approval.ExpiresAt) &&
        (approval.DecidedAt is null || ValidApprovalTime(approval.DecidedAt.Value));

    static bool ValidApprovalTime(long timestamp) =>
        timestamp >= DateTimeOffset.MinValue.ToUnixTimeMilliseconds() &&
        timestamp <= DateTimeOffset.MaxValue.ToUnixTimeMilliseconds();
}
