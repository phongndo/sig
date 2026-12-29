package api

import "../files"
import "../model"
import "../session"
import "core:encoding/json"

// Build a transient musical proposal in the caller's arena. The draft shares
// immutable IDs and text with the source and request. It cannot outlive either.
// Disk history, revision, assets and the original project remain untouched.
audition :: proc(
	root: string,
	p: ^model.Project,
	revision: int,
	edits: json.Object,
	origin: string,
) -> (
	^model.Project,
	string,
	string,
) {
	if p == nil {return nil, "project", "no project"}
	if why := arguments(
		edits,
		"version",
		"expected_revision",
		"request_id",
		"dry_run",
		"commands",
	); why != "" {
		return nil, "invalid", why
	}
	b, err := batch(edits, origin, false)
	if err != "" {return nil, "invalid", err}
	if number(edits, "expected_revision", revision) != revision {
		return nil, "conflict", "project changed before audition"
	}
	// The copy is private, even when reusing a dry-run envelope.
	b.dry_run = false
	proposal := new(session.State)
	proposal^ = {
		schema   = session.SCHEMA,
		revision = revision,
		project  = p^,
		origin   = origin,
	}
	fd, problem := files.open_dir(root)
	if problem != "" {return nil, "project", problem}
	defer files.close(fd)
	if why := apply_edits(fd, proposal, b); why != "" {return nil, "invalid", why}
	return &proposal.project, "", ""
}
