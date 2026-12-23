/++ SPDX-License-Identifier: Apache-2.0 ++/
module mbaete.secrets;

import core.sync.mutex : Mutex;

import std.algorithm.searching : startsWith;
import std.algorithm.sorting : sort;
import std.array : appender, join;
import std.digest.hmac : HMAC;
import std.digest.sha : SHA256;
import std.exception : collectException;
import std.file : read;
import std.format : format;
import std.regex : Regex, RegexException, matchAll, regex;
import std.string : indexOf, replace;
import mir.algebraic : match, optionalMatch;
import openai;

/// Env var carrying a persistent 256-bit key, hex-encoded; setting it turns
/// encryption on when nothing else decided.
enum encryptKeyEnv = "MBAETE_ENCRYPT_KEY";

/// A key is 256 bits, so 64 hex digits.
enum keyHexLength = 64;
private enum keyBytes = keyHexLength / 2;
/// Where a fresh key comes from on this platform.
private enum urandomPath = "/dev/urandom";

/++ One credential shape: a literal prefix plus the regex its body must
match. `name` only exists so a bad entry can be named back. +/
struct SecretPattern
{
    /// Shape name reported for a bad entry.
    string name;
    /// Literal prefix the token starts with.
    string prefix;
    /// Regex the token body must match.
    string bodyRegex;
}

/// Body of a token-shaped string: word characters plus the two separators
/// credentials use.
private enum tokenBody = "[A-Za-z0-9_-]";
/// Letters and digits, for keys that never carry a separator.
private enum plainBody = "[A-Za-z0-9]";

/++ Built-in credential shapes, listed longest prefix first so
`sk-ant-api03-...` is read by its own shape and never by `sk-`. Two
high-entropy shapes the docs describe (a 40-char AWS secret and a 32-char
Fastly key) are left out: they are recognized by entropy, not by shape,
and guessing a threshold would encrypt text that is not a credential. +/
private enum SecretPattern[] builtInPatterns = [
    SecretPattern("github-pat", "ghp_", tokenBody ~ "{36,64}"),
    SecretPattern("github-oauth", "gho_", tokenBody ~ "{36,64}"),
    SecretPattern("github-user", "ghu_", tokenBody ~ "{36,64}"),
    SecretPattern("github-server", "ghs_", tokenBody ~ "{36,64}"),
    SecretPattern("github-refresh", "ghr_", tokenBody ~ "{36,64}"),
    SecretPattern("openai-project", "sk-proj-", tokenBody ~ "{40,80}"),
    SecretPattern("openai-legacy", "sk-", tokenBody ~ "{20,128}"),
    SecretPattern("anthropic", "sk-ant-api03-", tokenBody ~ "{24,80}"),
    SecretPattern("aws-access-key", "AKIA", plainBody ~ "{16,20}"),
    SecretPattern("google-api", "AIza", plainBody ~ "{30,45}"),
    SecretPattern("huggingface", "hf_", tokenBody ~ "{32,64}"),
    SecretPattern("stripe-secret-live", "sk_live_", tokenBody ~ "{16,128}"),
    SecretPattern("stripe-pub-live", "pk_live_", tokenBody ~ "{16,128}"),
    SecretPattern("stripe-secret-test", "sk_test_", tokenBody ~ "{16,128}"),
    SecretPattern("stripe-pub-test", "pk_test_", tokenBody ~ "{16,128}"),
    SecretPattern("slack-bot", "xoxb-", tokenBody ~ "{16,80}"),
    SecretPattern("slack-user", "xoxp-", tokenBody ~ "{16,80}"),
    SecretPattern("vercel", "vercel_", tokenBody ~ "{32,64}"),
    SecretPattern("gitlab-pat", "glpat-", tokenBody ~ "{16,40}"),
    SecretPattern("datadog", "ddapi_", tokenBody ~ "{24,64}"),
    SecretPattern("pypi", "pypi-", tokenBody ~ "{20,64}"),
    SecretPattern("npm", "npm_", tokenBody ~ "{20,64}"),
    SecretPattern("supabase", "sbp_", tokenBody ~ "{20,64}"),
    SecretPattern("grafana", "glc_", tokenBody ~ "{20,64}"),
    SecretPattern("sendgrid", "SG.", tokenBody ~ "{40,80}"),
    SecretPattern("twilio", "SK", plainBody ~ "{24,40}"),
];

/++
Recognized credential tokens, masked on the way to the provider and put back
on the way in, so the provider never reads a real secret.

The mask keeps the prefix and the length of a token, so the model sees a
plausible token of the same shape instead of ciphertext. Only values this
session actually emitted are put back, so a token-shaped string the model
invented passes through untouched. The session key is random unless a hex
key is configured; the same key and tweak always mask a token the same way.
+/
final class SecretShield
{
    /// Owned buffer, so destroy can zero it.
    private ubyte[] key;
    private string tweak;
    private Regex!char matcher;
    private SecretPattern[] patterns;
    /// Ciphertext this session emitted -> the value behind it.
    private string[string] registry;
    /// Guards the registry: side-loop threads mask and unmask at once.
    private Mutex registryLock;
    private bool dead;

    /++
    `keyHex` null or empty picks a fresh 256-bit key; `tweak` is a
    non-secret string that diversifies the masks for a given key.
    +/
    this(const(string) keyHex, const(string) tweak, SecretPattern[] extra)
    {
        registryLock = new Mutex;
        key = keyHex.length ? decodeKey(keyHex) : randomKey();
        this.tweak = tweak is null ? "" : tweak.idup;
        patterns = builtInPatterns ~ extra;
        foreach (p; patterns)
            validate(p);
        sort!((a, b) => a.prefix.length > b.prefix.length)(patterns);
        matcher = buildMatcher(patterns);
    }

    /// Mask every recognized token in `text`; a text with none is returned
    /// unchanged.
    string encryptText(const(string) text)
    {
        if (dead)
            throw new Exception(destroyedText);
        if (!text.length)
            return text;
        // `pre` is the whole text before the match, not the gap since the
        // last one, so the walk keeps its own cursor: appending `pre` every
        // time would re-emit the tokens already replaced.
        string masked;
        size_t cursor;
        foreach (m; matchAll(text, matcher))
        {
            masked ~= text[cursor .. m.pre.length];
            masked ~= fake(m.hit);
            cursor = m.pre.length + m.hit.length;
        }
        return masked ~ text[cursor .. $];
    }

    /++
    Swap the ciphertext this session emitted for the value behind it.
    Anything else, model-invented or from another session, is left alone.
    +/
    string reverseKnown(const(string) text)
    {
        if (dead)
            return text;
        synchronized (registryLock)
        {
            if (registry.length == 0)
                return text;
            // Longest first: were a shorter ciphertext ever to sit inside a
            // longer one, replacing it first would corrupt the longer one and
            // the real value would never come back.
            string result = text;
            auto ciphers = registry.keys;
            sort!((a, b) => a.length > b.length)(ciphers);
            foreach (cipher; ciphers)
                result = result.replace(cipher, registry[cipher]);
            return result;
        }
    }

    /++
    A copy of `messages` with every token in its content, its text parts and
    its tool-call arguments masked. The caller's messages are untouched, so
    the history keeps the real values.
    +/
    ChatMessage[] encryptMessages(scope ChatMessage[] messages)
    {
        if (dead)
            throw new Exception(destroyedText);
        auto masked = new ChatMessage[](messages.length);
        foreach (i, message; messages)
        {
            ChatMessage copy = message;
            copy.content = maskContent(message.content);
            if (message.toolCalls.length)
            {
                copy.toolCalls = message.toolCalls.dup;
                foreach (ref call; copy.toolCalls)
                    call.function_.arguments = encryptText(call.function_.arguments);
            }
            masked[i] = copy;
        }
        return masked;
    }

    /// Drop the key material and every plaintext this session saw.
    void destroy()
    {
        if (dead)
            return;
        key[] = 0;
        tweak = null;
        registry = null;
        dead = true;
    }

    /// Whether `destroy` has already run.
    @property bool destroyed() const
    {
        return dead;
    }

private:
    enum destroyedText = "the secret shield has been destroyed";

    /++
    Mask the message body: a string, or each text part of a list. The
    branches assign into a copy instead of returning one, because the
    algebraic visitor fuses the types a branch returns and the fused order
    is not the one the content field is declared with.
    +/
    ChatMessageContent maskContent(ChatMessageContent content)
    {
        ChatMessageContent masked = content;
        content.match!(
            (string text) { masked = ChatMessageContent(encryptText(text)); },
            (ChatUserMessageContentItem[] items) {
            auto copy = new ChatUserMessageContentItem[](items.length);
            foreach (i, part; items)
                copy[i] = maskPart(part);
            masked = ChatMessageContent(copy);
        },
            (typeof(null) _) {},
        );
        return masked;
    }

    /// Only text carries credentials: images and files pass through whole.
    ChatUserMessageContentItem maskPart(ChatUserMessageContentItem part)
    {
        ChatUserMessageContentItem masked = part;
        part.match!(
            (ChatUserMessageTextContent text) {
            masked = ChatUserMessageContentItem(
                ChatUserMessageTextContent(encryptText(text.text)));
        },
            (ChatUserMessageImageContent _) {},
            (ChatUserMessageFileContent _) {},
        );
        return masked;
    }

    /// One token: the prefix stays, the body is masked to the same length.
    string fake(const(string) token)
    {
        foreach (p; patterns)
            if (token.startsWith(p.prefix))
            {
                const 
                body = token[p.prefix.length .. $];
                if (!body.length)
                    return token;
                const replacement = p.prefix ~ fakeBody(body);
                synchronized (registryLock)
                    registry[replacement] = token;
                return replacement;
            }
        return token;
    }

    /++
    An HMAC stream of the key over tweak and body, mapped onto the body's
    alphabet: same length, same character set, and the same token masks to
    the same fake for as long as the key lives.
    +/
    string fakeBody(const(string) 
        body)
    {
        auto out_ = appender!string();
        auto block = stream(cast(const(ubyte)[])
            body);
        size_t filled;
        while (filled < body.length)
        {
            foreach (b; block)
            {
                if (filled == body.length)
                    break;
                out_.put(fakeAlphabet[b % fakeAlphabet.length]);
                ++filled;
            }
            block = stream(block);
        }
        return out_.data;
    }

    /++
    Letters and digits only, never a separator: a fake has to match the
    shape it came from, and the plain shapes (`AKIA`, `AIza`, `SK`) take no
    `-` or `_` in their bodies. The alphabet stays a subset of every
    shape's body for that reason, so its size is fixed at 62.
    +/
    enum fakeAlphabet =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

    ubyte[] stream(const(ubyte)[] data)
    {
        auto mac = HMAC!SHA256(key);
        mac.put(cast(const(ubyte)[]) tweak);
        mac.put(data);
        return mac.finish().dup;
    }
}

/// A hex key, in the bytes it stands for.
private ubyte[] decodeKey(const(string) hex)
{
    if (hex.length != keyHexLength)
        throw new Exception(format(
                "encrypt_secrets_key must be %s hex digits (got %s)",
                keyHexLength, hex.length));
    auto bytes = new ubyte[](keyBytes);
    foreach (i, ref b; bytes)
    {
        const hi = hexDigit(hex[2 * i]);
        const lo = hexDigit(hex[2 * i + 1]);
        if (hi < 0 || lo < 0)
            throw new Exception("encrypt_secrets_key is not valid hex");
        b = cast(ubyte)((hi << 4) | lo);
    }
    return bytes;
}

/// One hex digit, -1 when it is not one.
private int hexDigit(const char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

/++
A fresh 256-bit key from the entropy source the platform always has. The
cast is the only unsafe step and it is confined here: `read` hands back a
buffer this function owns outright.
+/
private ubyte[] randomKey() @trusted
{
    return cast(ubyte[]) read(urandomPath, keyBytes);
}

/// A shape must carry all three fields and a body regex the engine accepts.
private void validate(const SecretPattern p)
{
    if (!p.name.length || !p.prefix.length || !p.bodyRegex.length)
        throw new Exception(format(
                "a secret pattern needs a name, a prefix and a body_regex (got '%s')",
                p.name));
    const broken = collectException!RegexException(
        regex(regexEscape(p.prefix) ~ p.bodyRegex));
    if (broken !is null)
        throw new Exception(format("invalid secret pattern '%s': %s",
                p.name, broken.msg));
}

/// One alternation, longest prefix first, so a token is read by the shape
/// that describes it best rather than the first that fits.
private Regex!char buildMatcher(const SecretPattern[] list)
{
    string[] branches;
    foreach (p; list)
        branches ~= "(?:" ~ regexEscape(p.prefix) ~ p.bodyRegex ~ ")";
    return regex(branches.join("|"));
}

/// A literal prefix inside a regex: punctuation quoted, not interpreted.
private string regexEscape(const(string) text)
{
    string escaped;
    foreach (const char c; text)
    {
        if (metachars.indexOf(c) >= 0)
            escaped ~= '\\';
        escaped ~= c;
    }
    return escaped;
}

private enum metachars = "\\.+*?()[]{}|^$";

version (unittest)
{
    @("a token keeps its prefix and its length, and comes back whole")
    unittest
    {
        auto shield = new SecretShield(null, null, null);
        const token = "ghp_0123456789abcdefghij0123456789abcdefgh";
        const text = "deploy with " ~ token ~ " now";
        const masked = shield.encryptText(text);
        assert(masked != text);
        assert(masked.length == text.length, "a fake must be the same size");
        assert(masked.startsWith("deploy with ghp_"), masked);
        assert(masked.indexOf(token) < 0, "the real token left the building");
        assert(shield.reverseKnown(masked) == text);
    }

    @("several tokens in one string are all masked, none re-emitted")
    unittest
    {
        auto shield = new SecretShield(null, null, null);
        const first = "ghp_0123456789abcdefghij0123456789abcdefgh";
        const second = "sk_test_0123456789abcdefghij";
        const text = first ~ " then " ~ second ~ " then " ~ first;
        const masked = shield.encryptText(text);
        assert(masked.length == text.length);
        assert(masked.indexOf(first) < 0 && masked.indexOf(second) < 0,
            "a token left in the clear: " ~ masked);
        // each end of the string still opens with the token's own prefix
        assert(masked.startsWith("ghp_"), masked);
        assert(masked[$ - first.length .. $].startsWith("ghp_"), masked);
        assert(shield.reverseKnown(masked) == text);
    }

    @("the longest prefix wins")
    unittest
    {
        auto shield = new SecretShield(null, null, null);
        const anthropic = "sk-ant-api03-0123456789abcdefghij0123456789";
        const masked = shield.encryptText(anthropic);
        assert(masked.startsWith("sk-ant-api03-"), masked);
        assert(masked.length == anthropic.length);
        assert(shield.reverseKnown(masked) == anthropic);
    }

    @("the same token masks the same way, a different key does not")
    unittest
    {
        const token = "sk_test_0123456789abcdefghij";
        auto first = new SecretShield(null, null, null);
        auto sameKey = new SecretShield(
            "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
            null, null);
        auto otherTweak = new SecretShield(
            "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
            "project-a", null);
        assert(first.encryptText(token) != sameKey.encryptText(token),
            "a random key must not repeat");
        assert(sameKey.encryptText(token) == sameKey.encryptText(token));
        assert(sameKey.encryptText(token) != otherTweak.encryptText(token),
            "the tweak must diversify the mask");
    }

    @("a token-shaped string the model invents is not reversed")
    unittest
    {
        auto shield = new SecretShield(null, null, null);
        shield.encryptText("ghp_0123456789abcdefghij0123456789abcdefgh");
        const invented = "ghp_ZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ";
        assert(shield.reverseKnown(invented) == invented);
    }

    @("a configured pattern matches, a broken one is refused by name")
    unittest
    {
        const token = "myapp_a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4";
        auto shield = new SecretShield(null, null,
            [SecretPattern("app-key", "myapp_", plainBody ~ "{32}")]);
        const masked = shield.encryptText(token);
        assert(masked.startsWith("myapp_") && masked.length == token.length);
        assert(shield.reverseKnown(masked) == token);

        const broken = collectException!Exception(new SecretShield(null, null,
                [SecretPattern("app-key", "myapp_", "[")]));
        assert(broken !is null && broken.msg.indexOf("app-key") >= 0, broken.msg);
    }

    @("messages are masked on a copy, never in place")
    unittest
    {
        auto shield = new SecretShield(null, null, null);
        const token = "ghp_0123456789abcdefghij0123456789abcdefgh";
        ChatMessage[] messages = [userChatMessage("use " ~ token)];
        messages[0].toolCalls = [
            ChatMessageToolCall("call-1",
                ChatMessageFunctionCall("run", "{\"token\":\"" ~ token ~ "\"}"))
        ];

        auto masked = shield.encryptMessages(messages);
        assert(messages[0].getAllTextContent().indexOf(token) >= 0,
            "the caller's message must keep the real value");
        assert(masked[0].getAllTextContent().indexOf(token) < 0);
        assert(masked[0].toolCalls[0].function_.arguments.indexOf(token) < 0);
        assert(shield.reverseKnown(masked[0].toolCalls[0].function_.arguments)
                .indexOf(token) >= 0);
    }

    @("text parts are masked and image parts are left alone")
    unittest
    {
        auto shield = new SecretShield(null, null, null);
        const token = "hf_0123456789abcdefghij0123456789abcdefghij";
        ChatMessage message = userChatMessageWithImages("key " ~ token,
            ["data:image/png;base64,AAAA"]);

        auto masked = shield.encryptMessages([message]);
        string seen;
        masked[0].content.optionalMatch!(
            (string text) { seen = text; },
            (ChatUserMessageContentItem[] items) {
            foreach (item; items)
                item.optionalMatch!(
                    (ChatUserMessageTextContent text) { seen ~= text.text; },
                    (ChatUserMessageImageContent image) {
                    assert(image.imageUrl.url == "data:image/png;base64,AAAA");
                },
                );
        },
        );
        assert(seen.indexOf(token) < 0, seen);
        assert(seen.indexOf("hf_") >= 0, seen);
    }

    @("destroy drops the key and the registry")
    unittest
    {
        auto shield = new SecretShield(null, null, null);
        const token = "ghp_0123456789abcdefghij0123456789abcdefgh";
        const masked = shield.encryptText(token);
        shield.destroy();
        assert(shield.destroyed);
        assert(shield.reverseKnown(masked) == masked, "nothing left to reverse");
        assert(collectException!Exception(shield.encryptText(token)) !is null);
    }
}
