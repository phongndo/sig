// The MinGW fixture link uses a COFF object. Odin supplies DllMain itself
// for ordinary -build-mode:shared builds. Our fixtures have no main proc.
package fixture_entry

import "base:runtime"

when ODIN_OS == .Windows && ODIN_BUILD_MODE == runtime.Odin_Build_Mode_Type.Object {
	@(link_name = "DllMain", linkage = "strong", require)
	fixture_entry :: proc "system" (module: rawptr, reason: u32, reserved: rawptr) -> b32 {
		context = runtime.default_context()
		switch runtime.DLL_Forward_Reason(reason) {
		case .Process_Attach:
			runtime._startup_runtime()
		case .Process_Detach:
			runtime._cleanup_runtime()
		case .Thread_Attach, .Thread_Detach:
		}
		return true
	}
}
