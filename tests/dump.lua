function DUMP(t, depth, ind)
  ind = ind or ""; depth = depth or 2
  if type(t) ~= "table" then return tostring(t) end
  if depth <= 0 then local n=0 for _ in pairs(t) do n=n+1 end return "{#"..n.."}" end
  local o = {}
  for k, v in pairs(t) do
    local s = type(v)=="table" and (rawget(v,"_d") and "<ent>" or DUMP(v, depth-1, ind.."  ")) or tostring(v)
    o[#o+1] = ind.."  "..tostring(k).." = "..s
  end
  table.sort(o)
  return "{\n"..table.concat(o,"\n").."\n"..ind.."}"
end
