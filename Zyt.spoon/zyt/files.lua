--- Writing into the state directory, so that a write which fails costs nothing
--- that was already there. Nothing from Hammerspoon in here, and the file
--- system is handed in (`M.fs` is the real one), which is what lets a spec make
--- a write fail the way a full disk does.
local M = {}

--- Put `contents` in place of `path`, whole, or leave `path` as it was.
--- Returns true, or nil and the reason.
---
--- A full disk does not always stop the write: the text may only have reached
--- a buffer, and then it is the close that finds no room for it. Both answers
--- count. Renaming a temporary that was cut short is how a whole record came to
--- be replaced by the first part of itself.
function M.replace(path, contents, fs)
  local temporary = path .. ".tmp"
  local file, err = fs.open(temporary, "w")
  if not file then
    return nil, err
  end
  local written, writeErr = file:write(contents)
  local closed, closeErr = file:close()
  if not written or not closed then
    fs.remove(temporary)
    return nil, writeErr or closeErr
  end
  local renamed, renameErr = fs.rename(temporary, path)
  if not renamed then
    fs.remove(temporary)
    return nil, renameErr
  end
  return true
end

--- Add `text` to the end of `path`. Returns true, or nil and the reason: a row
--- that did not reach the disk is one the caller has to say something about,
--- and the close can be the only place that knows.
function M.append(path, text, fs)
  local file, err = fs.open(path, "a")
  if not file then
    return nil, err
  end
  local written, writeErr = file:write(text)
  local closed, closeErr = file:close()
  if not written or not closed then
    return nil, writeErr or closeErr
  end
  return true
end

--- The real file system.
M.fs = { open = io.open, rename = os.rename, remove = os.remove }

return M
