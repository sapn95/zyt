local files = require("zyt.files")

local RECORD = "/state/intervals.csv"
local HEADER = "start,end,seconds,class,source,app"
local MORNING = "2026-09-14T08:00:00+02:00,2026-09-14T12:00:00+02:00,14400,work,app,Code"
local MEETING = "2026-09-14T13:00:00+02:00,2026-09-14T14:00:00+02:00,3600,work,calendar,calendar"

local OLD = table.concat({ HEADER, MORNING, MEETING, "" }, "\n")
local NEW = table.concat({ HEADER, MORNING, "" }, "\n")

--- A file system that fails where it is told to. `disk` is what a reader would
--- find afterwards, so a spec can say what became of the record. A write that
--- fails still leaves the first half of its text behind, and so does one that
--- only the close reports, because that is what a disk filling up does.
local function fakeFs(disk, failing)
  failing = failing or {}
  local fs = {}
  function fs.open(path, mode)
    if failing.open then
      return nil, path .. ": Permission denied"
    end
    if mode == "w" then
      disk[path] = ""
    end
    local file = {}
    function file.write(_, text)
      if failing.write or failing.close then
        text = text:sub(1, #text // 2)
      end
      disk[path] = (disk[path] or "") .. text
      if failing.write then
        return nil, "No space left on device"
      end
      return file
    end
    function file.close()
      if failing.close then
        return nil, "No space left on device"
      end
      return true
    end
    return file
  end
  function fs.rename(from, to)
    if failing.rename then
      return nil, from .. ": Operation not permitted"
    end
    disk[to], disk[from] = disk[from], nil
    return true
  end
  function fs.remove(path)
    disk[path] = nil
    return true
  end
  return fs
end

describe("files.replace", function()
  it("puts the new text in place of the old and leaves no temporary behind", function()
    local disk = { [RECORD] = OLD }
    assert.is_true(files.replace(RECORD, NEW, fakeFs(disk)))
    assert.same({ [RECORD] = NEW }, disk)
  end)

  it("keeps the record when the write stops part of the way", function()
    local disk = { [RECORD] = OLD }
    local ok, err = files.replace(RECORD, NEW, fakeFs(disk, { write = true }))
    assert.is_nil(ok)
    assert.equal("No space left on device", err)
    assert.same({ [RECORD] = OLD }, disk)
  end)

  it("keeps the record when it is the close that finds the disk full", function()
    -- The write filled a buffer and said yes. The close is the only call that
    -- knows the text never got to the disk.
    local disk = { [RECORD] = OLD }
    local ok, err = files.replace(RECORD, NEW, fakeFs(disk, { close = true }))
    assert.is_nil(ok)
    assert.equal("No space left on device", err)
    assert.same({ [RECORD] = OLD }, disk)
  end)

  it("keeps the record when the temporary cannot be opened", function()
    local disk = { [RECORD] = OLD }
    local ok, err = files.replace(RECORD, NEW, fakeFs(disk, { open = true }))
    assert.is_nil(ok)
    assert.equal(RECORD .. ".tmp: Permission denied", err)
    assert.same({ [RECORD] = OLD }, disk)
  end)

  it("keeps the record and clears the temporary away when the rename fails", function()
    local disk = { [RECORD] = OLD }
    local ok, err = files.replace(RECORD, NEW, fakeFs(disk, { rename = true }))
    assert.is_nil(ok)
    assert.equal(RECORD .. ".tmp: Operation not permitted", err)
    assert.same({ [RECORD] = OLD }, disk)
  end)
end)

describe("files.append", function()
  it("adds the text to the end of what is there", function()
    local disk = { [RECORD] = NEW }
    assert.is_true(files.append(RECORD, MEETING .. "\n", fakeFs(disk)))
    assert.same({ [RECORD] = OLD }, disk)
  end)

  it("starts the file when there is none", function()
    local disk = {}
    assert.is_true(files.append(RECORD, NEW, fakeFs(disk)))
    assert.same({ [RECORD] = NEW }, disk)
  end)

  it("says that a row did not reach the disk", function()
    local ok, err = files.append(RECORD, MEETING .. "\n", fakeFs({ [RECORD] = NEW }, { write = true }))
    assert.is_nil(ok)
    assert.equal("No space left on device", err)
  end)

  it("says so when only the close knows", function()
    local ok, err = files.append(RECORD, MEETING .. "\n", fakeFs({ [RECORD] = NEW }, { close = true }))
    assert.is_nil(ok)
    assert.equal("No space left on device", err)
  end)

  it("says so when the file cannot be opened", function()
    local ok, err = files.append(RECORD, MEETING .. "\n", fakeFs({ [RECORD] = NEW }, { open = true }))
    assert.is_nil(ok)
    assert.equal(RECORD .. ": Permission denied", err)
  end)
end)

describe("files.fs", function()
  it("is the file system the two are written for", function()
    -- The fake above is only worth something if the real handles answer the
    -- same way: a write that worked returns something true, and so does a
    -- close.
    local path = os.tmpname()
    assert.is_true(files.append(path, "old\n", files.fs))
    assert.is_true(files.append(path, "older\n", files.fs))
    assert.is_true(files.replace(path, "new\n", files.fs))
    local file = io.open(path, "r")
    local text = file:read("a")
    file:close()
    local temporary = io.open(path .. ".tmp", "r")
    os.remove(path)
    assert.equal("new\n", text)
    assert.is_nil(temporary)
  end)
end)
