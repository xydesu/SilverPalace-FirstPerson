-- SPFirstPerson wrapper template.
-- Keeps the original game module untouched under SPFP_OrigModule.luac,
-- loads it, installs the first-person toggle hook, and returns it unchanged.
local Orig = require("SPFP_OrigModule")
local ok, FP = pcall(require, "SPFirstPerson")
if ok and type(FP) == "table" and FP.Install then
    pcall(FP.Install, Orig, "SPFP_OrigModule")
end
return Orig
