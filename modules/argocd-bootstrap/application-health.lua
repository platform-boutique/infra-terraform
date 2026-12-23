local hs = { status = "Progressing", message = "Waiting for the first sync" }
local s = obj.status
if s == nil or s.operationState == nil then return hs end
local op = s.operationState
if op.phase == "Failed" or op.phase == "Error" then
  hs.status = "Degraded"
  hs.message = op.message or op.phase
  return hs
end
if op.phase ~= "Succeeded" then
  hs.message = op.message or "Syncing"
  return hs
end
if s.health == nil or s.reconciledAt == nil or op.finishedAt == nil or s.reconciledAt < op.finishedAt then
  hs.message = "Waiting for the health after the sync"
  return hs
end
if s.health.status == "Healthy" or s.health.status == "Degraded" then
  hs.status = s.health.status
end
hs.message = s.health.message or ""
return hs
