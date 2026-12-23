local hs = { status = "Progressing", message = "Waiting for the first sync" }
local s = obj.status
-- A child that cannot sync must not stay Progressing: a waiting sync of its parent never takes a newer commit, so a fix to the child's own
-- Application file would never arrive. Degraded ends that sync, and its retry takes the newest commit.
if s ~= nil and s.operationState == nil then
  for _, c in ipairs(s.conditions or {}) do
    if c.type == "ComparisonError" or c.type == "InvalidSpecError" then
      hs.status = "Degraded"
      hs.message = c.message
    end
  end
end
if s == nil or s.operationState == nil then return hs end
local op = s.operationState
if op.phase == "Failed" or op.phase == "Error" or (op.phase == "Running" and (op.retryCount or 0) >= 5) then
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
