import { z } from "zod";

export interface UsageEfficiencyAgentRow {
  agent: string;
  runs: number;
  turns: number;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  cacheHitRate: number;
  avgTokensPerRun: number;
  avgTurnsPerRun: number;
  reportedCostUsd: number | null;
}

export interface UsageEfficiencyView {
  since: number;
  runs: number;
  turns: number;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheWriteTokens: number;
  cacheHitRate: number;
  avgTokensPerRun: number;
  avgTurnsPerRun: number;
  reportedCostUsd: number | null;
  byAgent: UsageEfficiencyAgentRow[];
}

const efficiencyMetricsShape = {
  runs: z.number(),
  turns: z.number(),
  inputTokens: z.number(),
  outputTokens: z.number(),
  cacheReadTokens: z.number(),
  cacheWriteTokens: z.number(),
  cacheHitRate: z.number(),
  avgTokensPerRun: z.number(),
  avgTurnsPerRun: z.number(),
  reportedCostUsd: z.number().nullable(),
};

export const usageEfficiencySchema: z.ZodType<UsageEfficiencyView> = z.object({
  since: z.number(),
  ...efficiencyMetricsShape,
  byAgent: z.array(z.object({ agent: z.string(), ...efficiencyMetricsShape })),
});
