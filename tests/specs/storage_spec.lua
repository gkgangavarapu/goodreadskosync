local Storage = require("goodreadskosync.storage")

describe("storage", function()
    it("persists and reloads values through the fallback backend", function()
        Storage.setBaseDir("./tests/.tmp/storage")
        Storage.reset()
        local store = Storage.open("settings")
        store:set("sync_interval", 300)
        store:set("nested", { a = 1, b = { "x", "y" } })
        assert_true(store:flush())

        -- Drop the cache so the reload genuinely comes from the file.
        Storage.clearCache()
        local reopened = Storage.open("settings")
        assert_equal(300, reopened:get("sync_interval"))
        local nested = reopened:get("nested")
        assert_equal(1, nested.a)
        assert_equal("y", nested.b[2])
    end)

    it("reuses the opened store instead of re-reading the file", function()
        Storage.setBaseDir("./tests/.tmp/storage")
        Storage.reset()
        assert_true(Storage.open("settings") == Storage.open("settings"))
        -- ... but a fresh store after clearCache.
        local first = Storage.open("settings")
        Storage.clearCache()
        assert_false(first == Storage.open("settings"))
    end)

    it("re-reads from disk after clearCache", function()
        Storage.setBaseDir("./tests/.tmp/storage")
        Storage.reset()
        Storage.open("settings"):set("from_disk", "written by the test")
        Storage.open("settings"):flush()

        -- Simulate another writer touching the file behind the cache's back.
        Storage.clearCache()
        local path = "./tests/.tmp/storage/settings.lua"
        local file = io.open(path, "r")
        assert_not_nil(file)
        local disk = file:read("*a")
        file:close()
        assert_true(disk:find("written by the test", 1, true) ~= nil)
    end)

    it("returns the default for a missing key", function()
        Storage.setBaseDir("./tests/.tmp/storage")
        local store = Storage.open("missing")
        assert_equal("fallback", store:get("nope", "fallback"))
        assert_false(store:has("nope"))
    end)

    it("drops the cache after a background task wrote to disk", function()
        Storage.setBaseDir("./tests/.tmp/storage")
        Storage.reset()
        local store = Storage.open("settings")
        store:set("value", "parent")
        store:flush()
        assert_equal("parent", Storage.open("settings"):get("value"))

        -- Simulate a forked child writing the store file after the parent
        -- cached its copy.
        local file = io.open("./tests/.tmp/storage/settings.lua", "w")
        file:write('return { value = "child" }\n')
        file:close()

        package.preload["ui/uimanager"] = function()
            return { scheduleIn = function() end }
        end
        local Tasks = require("goodreadskosync.tasks")
        local completed, ran = Tasks.runSilent(function() return true end)
        assert_true(completed)
        assert_true(ran)
        assert_equal("child", Storage.open("settings"):get("value"))
    end)

    it("deletes keys", function()
        Storage.setBaseDir("./tests/.tmp/storage")
        local store = Storage.open("deleteme")
        store:set("a", 1)
        store:flush()
        store:delete("a")
        store:flush()
        assert_false(Storage.open("deleteme"):has("a"))
    end)

    it("treats setting a key to nil as a deletion", function()
        local ls = {
            data = { a = 1 },
            saveSetting = function(self, k, v) self.data[k] = v end,
            delSetting = function(self, k) self.data[k] = nil end,
            flush = function() end,
        }
        local store = Storage._open_luasettings("/tmp/test2.lua", ls)
        store:set("a", nil)
        assert_true(store:flush())
        assert_nil(ls.data.a)
    end)

    it("persists deletions through the LuaSettings backend", function()
        -- LuaSettings keeps every saved key, so a delete must call delSetting
        -- or the value reappears on the next open (e.g. saved password).
        local ls = {
            data = { email = "a@b.c", password = "secret" },
            saveSetting = function(self, k, v) self.data[k] = v end,
            delSetting = function(self, k) self.data[k] = nil end,
            flush = function(self) self.flushed = true end,
        }
        local store = Storage._open_luasettings("/tmp/test.lua", ls)
        assert_equal("secret", store:get("password"))
        store:delete("password")
        assert_true(store:flush())
        assert_nil(ls.data.password)
        assert_equal("a@b.c", ls.data.email)
        assert_true(ls.flushed)
    end)
end)
