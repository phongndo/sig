package preferences_test

import "core:sync"

// The Odin runner can run tests concurrently. Configuration lookup reads
// process-wide paths, so isolate fixtures that temporarily replace them.
fixture_env: sync.Mutex

@(deferred_none = restore_env_access)
use_test_env :: proc() {sync.mutex_lock(&fixture_env)}

restore_env_access :: proc() {sync.mutex_unlock(&fixture_env)}
