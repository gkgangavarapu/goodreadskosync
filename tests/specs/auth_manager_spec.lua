local Constants = require("goodreadskosync.constants")
local FakeHttp = require("support.fake_http")
local Manager = require("goodreadskosync.auth.manager")
local Session = require("goodreadskosync.auth.session")
local Storage = require("goodreadskosync.storage")

local HOME = [[<html><head><meta name="csrf-token" content="CSRF"></head>
<body><a href="/user/show/999">me</a></body></html>]]

local SIGN_IN_BODY = [[<html><body>
<form action="/ap/signin"><input name="email"/><input type="password" name="password"/></form>
</body></html>]]

local AP_FORM = [[<html><body>
<form name="signIn" method="post" action="https://www.goodreads.com/ap/signin/1">
<input type="hidden" name="formToken" value="tok"/>
<input type="email" name="email"/><input type="password" name="password"/>
</form></body></html>]]

local SIGN_IN_LINK = [[<html><a href="https://www.goodreads.com/ap/signin?language=en_US&amp;openid.assoc_handle=web_na">Sign in with email</a></html>]]

local function valid_session()
    local session = Session.new()
    session.cookies = "_session_id2=abc; at-main=1"
    Session.mark_valid(session)
    Session.save(session)
end

describe("auth.manager session", function()
    it("reports not authenticated without a session", function()
        Storage.reset()
        assert_false(Manager.is_authenticated())
        local account, err = Manager.get_account()
        assert_nil(account)
        assert_equal(Constants.ERROR.AUTH_REQUIRED, err)
    end)

    it("validates a stored session and extracts CSRF and user id", function()
        Storage.reset()
        valid_session()
        local transport = FakeHttp.scripted({ { status = 200, body = HOME } })
        local ok = Manager.validate_session({ transport = transport })
        assert_true(ok)
        local session = Session.load()
        assert_equal("999", session.user_id)
        assert_equal("CSRF", session.csrf_token)
        assert_equal("valid", session.state)
    end)

    it("marks the session expired when Goodreads serves sign-in", function()
        Storage.reset()
        valid_session()
        local transport = FakeHttp.scripted({ { status = 200, body = SIGN_IN_BODY } })
        local ok, err = Manager.validate_session({ transport = transport })
        assert_false(ok)
        assert_equal(Constants.ERROR.AUTH_REQUIRED, err)
        assert_equal("expired", Session.load().state)
    end)

    it("keeps the session on a network error", function()
        Storage.reset()
        valid_session()
        local transport = FakeHttp.scripted({ { ok = false } })
        local ok, err = Manager.validate_session({ transport = transport })
        assert_false(ok)
        assert_equal(Constants.ERROR.NETWORK_ERROR, err)
        assert_equal("valid", Session.load().state)
    end)

    it("falls back to the homepage when /review/list is WAF-challenged", function()
        Storage.reset()
        valid_session()
        local transport = FakeHttp.scripted({
            { status = 202 },
            { status = 200, body = HOME },
        })
        local ok = Manager.validate_session({ transport = transport })
        assert_true(ok)
        local session = Session.load()
        assert_equal("999", session.user_id)
        assert_equal("CSRF", session.csrf_token)
        assert_equal("valid", session.state)
    end)

    it("does not discard a valid session when both check pages are challenged", function()
        Storage.reset()
        valid_session()
        local transport = FakeHttp.scripted({
            { status = 202 },
            { status = 202 },
        })
        local ok, err = Manager.validate_session({ transport = transport })
        assert_false(ok)
        assert_equal(Constants.ERROR.SIGNIN_BLOCKED, err)
        assert_equal("valid", Session.load().state)
    end)

    it("logs out and clears the session", function()
        Storage.reset()
        valid_session()
        assert_true(Manager.logout())
        assert_false(Manager.is_authenticated())
    end)

    it("logs in and persists the session", function()
        Storage.reset()
        local transport = FakeHttp.scripted({
            { status = 200, body = SIGN_IN_LINK },
            { status = 200, body = AP_FORM },
            { status = 302, headers = {
                location = "https://www.goodreads.com/",
                ["set-cookie"] = "_session_id2=abc; at-main=1",
            } },
            { status = 200, body = HOME },
            { status = 200, body = HOME },
        })
        local ok, account = Manager.login("me@example.com", "secret", { transport = transport })
        assert_true(ok)
        assert_equal("999", account.id)
        assert_true(Manager.is_authenticated())
    end)

    it("keeps the OTP login context across subprocess-style calls", function()
        Storage.reset()
        local OTP_START = [[<html><body><form method="post" action="">
<h2>Verify it's you</h2><p>We will email you a One Time Password (OTP).</p>
<input type="submit"><span>Send OTP</span></form></body></html>]]
        local OTP_PAGE = [[<html><body><p>Verification required</p>
<p>One Time Password (OTP) sent to me@example.com. Please enter it below.</p>
<form method="post" action="verify"><input type="hidden" name="token" value="T"/>
<input type="text" name="code"/><input type="submit"/></form></body></html>]]
        local transport = FakeHttp.scripted({
            { status = 200, body = SIGN_IN_LINK },
            { status = 200, body = AP_FORM },
            { status = 200, body = OTP_START },
            { status = 302, headers = {
                location = "https://www.goodreads.com/ap/otp?x=1",
            } },
            { status = 200, body = OTP_PAGE },
            { status = 302, headers = {
                location = "https://www.goodreads.com/",
                ["set-cookie"] = "_session_id2=abc; at-main=1",
            } },
            { status = 200, body = HOME },
            { status = 200, body = HOME },
        })
        local ok, err, first = Manager.login("me@example.com", "secret", {
            transport = transport, attempts = 1,
        })
        assert_false(ok)
        assert_equal(Constants.ERROR.AUTH_REQUIRED, err)
        assert_true(first.needs_otp)
        assert_equal("me@example.com", first.otp_sent_to)
        -- The returned context must be serializable across the subprocess pipe.
        assert_true(type(first.ctx) == "table")
        assert_true(type(first.ctx.http) == "table")
        assert_nil(first.ctx.http.get)
        assert_nil(first.ctx.last_body)

        local ok2, account = Manager.submit_otp("123456", { transport = transport })
        assert_true(ok2)
        assert_equal("999", account.id)
        assert_true(Manager.is_authenticated())
        -- Pending context is cleared after success.
        local ok3 = Manager.submit_otp("123456", { transport = transport })
        assert_false(ok3)
    end)
end)
