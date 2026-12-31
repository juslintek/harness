import { onProposalChange, type ProposalChange, setProposalWakeWriter } from "./proposal-events";
import {
  decideProposal,
  getProposal,
  listProposals,
  type ProposalView,
  propose,
  review,
} from "./proposals";
import { contextForMember } from "./repo";
import { effective, explain, setPolicy } from "./resolve";

export type { ProposalChange, ProposalView };
export {
  contextForMember,
  decideProposal,
  effective,
  explain,
  getProposal,
  listProposals,
  onProposalChange,
  propose,
  review,
  setPolicy,
  setProposalWakeWriter,
};
