"""The advisory transport, `scripts/advisory/transport.py` (#3085): each rule it holds, one class to a rule.

A port of the cases that cover those rules in `tests/test_advisory.py` of combsmith/software-factory at commit
edc4a4ad2ba203468f2a7d2d6407e542a8b6852b. Run through tests/advisory_transport.bats, which names each class.

Nothing here reaches the network: the transport is held by what it refuses before it sends anything, by what a
stand-in opener was handed, and by what it reads of a stand-in socket. A connection or a look-up a test does not
stand in for raises."""
from __future__ import annotations

import io
import json
import os
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / "scripts" / "advisory"))

import transport  # noqa: E402  (found by the path set above)

HOST = "advisory-readers.openai.azure.com"
BEDROCK = "bedrock-runtime.us-west-2.amazonaws.com"
KEY = "k" * 32
ID = "resp_0123456789abcdef"
ASKED = {"model": "a-deployment", "input": "the prompt", "background": True, "store": True}
CHAT = {"model": "a-deployment", "messages": [{"role": "user", "content": "the prompt"}]}


class Framed(io.BytesIO):
    """An answer's body, framed as Azure frames one: by the frame its headers say, or else by the length of the body."""
    headers = {}

    def __init__(self, body: bytes = b""):
        super().__init__(body)
        said = type(self).headers
        framed = {k.lower() for k in said.keys()} & {"content-length", "transfer-encoding"}
        self.headers = said if framed else dict(said, **{"Content-Length": str(len(body))})


class Answer(Framed):
    status = 200
    headers = {"Content-Type": "application/json; charset=utf-8", "Retry-After": "7", "Set-Cookie": "c=1"}

    def __init__(self, body: bytes = b""):
        super().__init__(body)
        self.asked = []         # what each read of this answer asked, its own and no other's

    def read(self, size=-1):
        self.asked.append(size)
        return super().read(size)


class Capture:
    """An opener that keeps what it was handed and answers one body."""

    def __init__(self, body: bytes = b'{"status": "queued"}', answer=Answer):
        self.sent, self.answers, self._body, self._answer = [], [], body, answer

    def open(self, fullurl, data=None, timeout=None):
        self.sent.append((fullurl, timeout))
        self.answers.append(self._answer(self._body))
        return self.answers[-1]


class Real:
    """An opener that answers by the transport's own response over raw bytes, which stay readable once it closes them;
    or a connection's socket that keeps what is sent it and answers the same."""

    def __init__(self, raw: bytes, response=transport._Response):
        self.wire, self.response, self.sent = io.BytesIO(raw), response, []
        self.wire.close = lambda: None

    def makefile(self, mode):
        return self.wire

    def sendall(self, data):
        self.sent.append(bytes(data))

    def close(self):
        pass

    def open(self, fullurl, data=None, timeout=None):
        got = self.response(self)
        got.begin()
        if got.status >= 400:
            raise transport.urllib.error.HTTPError(fullurl.full_url, got.status, "x", got.headers, got)
        return got


class Refused:
    """An opener whose host refused it: an error of urllib's, as one raised after the request was written would be."""

    def open(self, fullurl, data=None, timeout=None):
        raise transport.urllib.error.URLError(ConnectionResetError())


class Refuses:
    """The opener of every transport a test makes and hands no stand-in: it raises, so that no test reaches the network,
    even by mistake."""

    def open(self, fullurl, data=None, timeout=None):
        raise AssertionError("a test reached for the network")


def live(opener=None, host: str = HOST, key: str = KEY, seconds: int = 30) -> transport.Live:
    client = transport.Live(host, key, seconds)
    client.opener = Refuses() if opener is None else opener
    return client


def wired(real: Real):
    """The transport's own opener, handler, connection and response, over a socket that reaches nothing."""
    return mock.patch.object(transport._Connection, "connect", lambda connection: setattr(connection, "sock", real))


class Offline(unittest.TestCase):
    def setUp(self):
        # What a test does not stand in for raises before it connects or looks a host up.
        for owner, name in ((transport.http.client.HTTPSConnection, "connect"), (transport.socket, "getaddrinfo")):
            held = mock.patch.object(owner, name, side_effect=AssertionError("network"))
            held.start()
            self.addCleanup(held.stop)


class HostForm(Offline):
    def test_an_azure_host_is_matched_whole(self):
        # One host, of the forms Azure serves a model's API under, written as the configuration names it: no port, no
        # user, no path, no other case, and no host that only ends as one does.
        for host in (HOST, "f.openai.azure.com", "advisory-readers.services.ai.azure.com",
                     "advisory-readers.cognitiveservices.azure.com"):
            opener = Capture()
            live(opener, host).send(transport.read(ID))
            self.assertEqual(opener.sent[0][0].full_url, "https://%s/openai/v1/responses/%s" % (host, ID))
        transport.Live("f" * 63 + ".openai.azure.com", KEY, 30)

        class Text(str):
            def __str__(self):
                return "example.com"
        with self.assertRaises(transport.Unanswered):
            transport.Live(Text(HOST), KEY, 30)
        for host in ("openai.azure.com", ".openai.azure.com", "a.b.openai.azure.com", "Factory.openai.azure.com",
                     "factory.openai.azure.com:8443", "u@factory.openai.azure.com", "factory.openai.azure.com/x",
                     "factory.openai.azure.com.example.com", "factory.openai.azure.com\n", "-f.openai.azure.com",
                     "f-.openai.azure.com", "example.com", "api.github.com", "factory.azure.com", "", None,
                     "factory.openai.azure.com#x", "factory.openai.azure.com?x", "f" * 64 + ".openai.azure.com",
                     "https://factory.openai.azure.com", "f@openai.azure.com", "f.openai-azure.com",
                     "f.openai.azure-com", "f.services-ai.azure.com", "f.services.ai-azure.com", "f.services.ai.azure-com",
                     "f.cognitiveservices-azure.com", "f.cognitiveservices.azure-com"):
            with self.assertRaises(transport.Unanswered, msg=repr(host)):
                transport.Live(host, KEY, 30)

    def test_a_bedrock_host_is_matched_whole(self):
        class Text(str):
            def __str__(self):
                return BEDROCK
        self.assertEqual([transport.family(h) for h in (HOST, BEDROCK, "bedrock-runtime.eu-central-1.amazonaws.com",
                                                    "bedrock-runtime.ap-southeast-1.amazonaws.com")],
                         ["azure", "bedrock", "bedrock", "bedrock"])
        for host in ("bedrock-runtime.amazonaws.com", "bedrock.us-west-2.amazonaws.com", "x." + BEDROCK, BEDROCK + ".example.com",
                     "bedrock-runtime-fips.us-west-2.amazonaws.com", "bedrock-runtime.us-gov-west-1.amazonaws.com",
                     "bedrock-runtime.cn-north-1.amazonaws.com.cn", BEDROCK + ":443", "u@" + BEDROCK, BEDROCK.title(),
                     BEDROCK + "\n", "bedrock-runtime.us-west-22.amazonaws.com", "bedrock-runtime.us-west-2.amazonaws-com",
                     "bedrock-runtime-us-west-2.amazonaws.com", "bedrock-runtime/us-west-2.amazonaws.com",
                     "bedrock-runtime.us-west-2xamazonaws.com", "bedrock-runtime.us-northwests-1.amazonaws.com",
                     "bedrock-runtime.us-" + "a" * 59 + "-1.amazonaws.com", "", None, Text(BEDROCK)):
            self.assertEqual(transport.family(host), "", msg=repr(host))
            with self.assertRaises(transport.Unanswered, msg=repr(host)):
                transport.Live(host, KEY, 30)

    def test_a_google_host_is_of_no_family(self):
        # The factory's third family is not ported.
        google = "generativelanguage.googleapis.com"
        self.assertEqual(transport.family(google), "")
        with self.assertRaises(transport.Unanswered):
            transport.Live(google, KEY, 30)


class KeyHeader(Offline):
    def test_azure_is_sent_its_key_as_api_key_alone(self):
        opener = Capture()
        answer = live(opener).send(transport.create(ASKED))
        self.assertEqual(answer, {"status": 200, "headers": {"content-type": "application/json; charset=utf-8", "retry-after": "7"},
                                  "body": {"status": "queued"}})
        sent, timeout = opener.sent[0]
        self.assertEqual((sent.full_url, sent.get_method(), sent.get_header("Api-key"), timeout),
                         ("https://%s/openai/v1/responses" % HOST, "POST", KEY, 30))
        self.assertEqual((transport.json.loads(sent.data), sent.get_header("Content-type")), (ASKED, "application/json"))
        self.assertIsNone(sent.get_header("Authorization"))

    def test_bedrock_is_sent_its_key_as_a_bearer_token_alone(self):
        opener = Capture()
        live(opener, BEDROCK).send(transport.chat(CHAT))
        sent, timeout = opener.sent[0]
        self.assertEqual((sent.full_url, sent.get_method(), sent.get_header("Authorization"), sent.get_header("Api-key"), timeout,
                          json.loads(sent.data)),
                         ("https://%s/openai/v1/chat/completions" % BEDROCK, "POST", "Bearer " + KEY, None, 30, CHAT))


class RequestsAllowed(Offline):
    def test_a_request_is_one_of_five_acts_and_names_no_method_or_path(self):
        # The five requests of the two APIs, and no other. A caller names an act, never a method or a path: the
        # transport alone writes those. A stored response is deleted by its id alone.
        self.assertEqual([transport.wire(r) for r in (transport.create(ASKED), transport.chat(ASKED), transport.read(ID), transport.cancel(ID),
                                                  transport.delete(ID))],
                         [("POST", "/openai/v1/responses", ASKED), ("POST", "/openai/v1/chat/completions", ASKED),
                          ("GET", "/openai/v1/responses/" + ID, None), ("POST", "/openai/v1/responses/%s/cancel" % ID, {}),
                          ("DELETE", "/openai/v1/responses/" + ID, None)])
        self.assertEqual(transport.delete(ID), {"act": "delete", "id": ID, "body": None})
        self.assertEqual(transport.read(ID), {"act": "read", "id": ID, "body": None})
        refused = [("delete", ID, {}), ("delete", None, None), ("delete", None, ASKED), ("list", None, None), ("list", ID, None), ("create", None, None), ("create", None, {}),
                   ("create", None, []), ("chat", None, "text"), ("create", ID, ASKED), ("chat", ID, ASKED),
                   ("read", ID, {}), ("read", ID, ASKED), ("cancel", ID, {}), ("read", None, None), ("cancel", None, None),
                   (None, None, ASKED), (["create"], None, ASKED), ("POST", None, ASKED)]
        for ident in ("", "..", "a/b", "a b", "a?b", "a#b", "a%2Fb", ID + "\n", ID + "/cancel", "a" * 201, 7, b"resp_1"):
            refused += [("read", ident, None), ("cancel", ident, None), ("delete", ident, None)]
        for act, ident, body in refused:
            with self.assertRaises(transport.Unanswered, msg=(act, ident, body)):
                transport.request(act, ident, body)
        self.assertEqual(transport.read("a" * 200)["id"], "a" * 200)

        class Any(str):         # text of another class, which says it equals whatever it is compared with
            __hash__ = str.__hash__

            def __eq__(self, other):
                return True

        class Text(str):        # and one that writes itself as another text
            def __str__(self):
                return "../files"
        with self.assertRaises(transport.Unanswered):
            transport.request(Any("delete"), None, ASKED)
        with self.assertRaises(transport.Unanswered):
            transport.request(Any("delete"), ID, None)
        with self.assertRaises(transport.Unanswered):
            transport.read(Text(ID))

        class Lying(dict):      # a kind of dict that says it is not empty, and one that says it is
            def __bool__(self):
                return True

        class Hostile:          # an act whose own comparison raises
            def __eq__(self, other):
                raise RuntimeError("compared")
        for act, body in (("create", Lying()), ("chat", Lying()), (Hostile(), ASKED), (Hostile(), None)):
            with self.assertRaises(transport.Unanswered, msg=(act, body)):
                transport.request(act, ID if body is None else None, body)
        # Each named request is held as `request` holds one, and a request built by hand with a part too few is refused.
        for made, given in ((transport.create, {}), (transport.chat, {}), (transport.create, Lying()), (transport.read, "../x"),
                            (transport.cancel, "../x"), (transport.cancel, Text(ID)), (transport.delete, "../x"),
                            (transport.delete, Text(ID)), (transport.delete, None)):
            with self.assertRaises(transport.Unanswered, msg=(made.__name__, given)):
                made(given)
        with self.assertRaises(transport.Unanswered):
            transport.wire({"act": "read", "id": ID})
        # A request built by hand is held to the same rules before it is written as a method and a path.
        for req in ({"act": "read", "id": "../files", "body": None}, {"act": "upload", "id": None, "body": ASKED},
                    {"act": "create", "id": None, "body": ASKED, "path": "/openai/v1/files"},
                    {"act": "create", "id": None, "body": ASKED, "host": "example.com"},
                    {"method": "POST", "path": "/openai/v1/files", "body": ASKED, "accept": "x"}, None):
            with self.assertRaises(transport.Unanswered, msg=req):
                transport.wire(req)

    def test_azure_is_sent_a_chat_and_a_responses_create_read_cancel_and_delete(self):
        # Each of the five is sent with its method, its path and its body, and a cancel's empty object is a body.
        opener = Capture()
        for req in (transport.chat(ASKED), transport.read(ID), transport.cancel(ID), transport.delete(ID)):
            live(opener).send(req)
        self.assertEqual([(s.get_method(), s.full_url, s.data, s.get_header("Content-type"), s.get_header("Api-key"))
                          for s, _ in opener.sent],
                         [("POST", "https://%s/openai/v1/chat/completions" % HOST, transport.json.dumps(ASKED).encode(),
                           "application/json", KEY), ("GET", "https://%s/openai/v1/responses/%s" % (HOST, ID), None, None, KEY),
                          ("POST", "https://%s/openai/v1/responses/%s/cancel" % (HOST, ID), b"{}", "application/json", KEY),
                          ("DELETE", "https://%s/openai/v1/responses/%s" % (HOST, ID), None, None, KEY)])
        # A request built by hand is held to the same rules before anything is opened.
        opener = Capture()
        for req in ({"act": "read", "id": "../files", "body": None}, {"act": "upload", "id": None, "body": ASKED},
                    {"act": "delete", "id": ID, "body": {}}, {"act": "delete", "id": "../files", "body": None},
                    {"act": "create", "id": None, "body": ASKED, "path": "/openai/v1/files"},
                    {"act": "create", "id": None, "body": ASKED, "host": "example.com"},
                    {"method": "POST", "path": "/openai/v1/files", "body": ASKED, "accept": "x"}, None):
            with self.assertRaises(transport.Unanswered, msg=req):
                live(opener).send(req)
        self.assertEqual(opener.sent, [])

    def test_bedrock_is_sent_a_chat_alone(self):
        opener = Capture()
        for req in (transport.create(ASKED), transport.read(ID), transport.cancel(ID), transport.delete(ID)):
            with self.assertRaises(transport.Unanswered, msg=req):
                live(opener, BEDROCK).send(req)
        self.assertEqual(opener.sent, [])
        live(opener, BEDROCK).send(transport.chat(CHAT))
        self.assertEqual(len(opener.sent), 1)


class NoRedirectNoProxy(Offline):
    def test_it_uses_no_proxy_of_the_environment(self):
        with mock.patch.dict(os.environ, {"https_proxy": "http://localhost:1", "HTTPS_PROXY": "http://localhost:1"}):
            handlers = transport.Live(HOST, KEY, 30).opener.handlers
        self.assertFalse(any(isinstance(h, transport.urllib.request.ProxyHandler) and h.proxies for h in handlers))

    def test_it_follows_no_redirect(self):
        handlers = transport.Live(HOST, KEY, 30).opener.handlers
        self.assertTrue(any(isinstance(h, transport._NoRedirect) for h in handlers))
        self.assertFalse(any(type(h) is transport.urllib.request.HTTPRedirectHandler for h in handlers))
        sent = transport.urllib.request.Request("https://%s/openai/v1/responses" % HOST)
        with self.assertRaises(transport.Unanswered):
            transport._NoRedirect().redirect_request(sent, None, 302, "Found", {}, "https://example.com/")
        for code in (301, 302, 303, 307, 308):
            class Moved:
                def open(self, fullurl, data=None, timeout=None, code=code):
                    raise transport.urllib.error.HTTPError(fullurl.full_url, code, "x", {"Location": "https://example.com/"},
                                                       io.BytesIO(b""))
            with self.assertRaises(transport.Unanswered, msg=code) as refused:
                live(Moved()).send(transport.create(ASKED))
            self.assertIn("redirect", str(refused.exception))
            self.assertIsNone(refused.exception.__context__)
        # urllib reads a redirect's Location before it asks where to go, so that one malformed raises another error and
        # one absent no refusal: each redirect is refused before any header of it is read, and its answer closed. An
        # opener of urllib's own, with no handler that reaches the network, answers each.
        class Redirected(transport.urllib.request.BaseHandler):
            handler_order = 100         # before the opener's own HTTPS handler, which would reach the network

            def __init__(self, code, location):
                self.code, self.location, self.fp, self.opened = code, location, io.BytesIO(b""), 0

            def https_open(self, req):
                self.opened += 1
                moved = b"" if self.location is None else b"Location: %s\r\n" % self.location
                # Held here, since urllib's answer closes what it wraps once nothing holds it.
                self.got = transport.urllib.response.addinfourl(
                    self.fp, transport.http.client.parse_headers(io.BytesIO(moved + b"Content-Length: 0\r\n\r\n")),
                    req.full_url, self.code)
                self.got.msg = "x"
                return self.got

        def redirected(code, location):
            answers = Redirected(code, location)
            opener = transport.urllib.request.OpenerDirector()
            for handler in (transport._NoRedirect(), transport.urllib.request.HTTPErrorProcessor(),
                            transport.urllib.request.HTTPDefaultErrorHandler(), answers):
                opener.add_handler(handler)
            return opener, answers
        for code in (301, 302, 303, 307, 308):
            for location in (b"https://[::1", b"https://[", None, b"https://example.com/"):
                opener, answers = redirected(code, location)
                with self.assertRaisesRegex(transport.Unanswered, "redirect", msg=(code, location)):
                    opener.open(sent, timeout=30)
                self.assertTrue(answers.fp.closed, (code, location))
                opener, answers = redirected(code, location)
                with self.assertRaisesRegex(transport.Unanswered, "redirect", msg=(code, location)) as refused:
                    live(opener).send(transport.create(ASKED))
                self.assertTrue(answers.fp.closed, (code, location))
                self.assertTrue(refused.exception.__suppress_context__ and refused.exception.__cause__ is None)
            # And through the opener the transport builds, whose handlers are urllib's own: one open, never a second.
            client, answers = transport.Live(HOST, KEY, 30), Redirected(code, b"https://[::1")
            client.opener.add_handler(answers)
            with self.assertRaisesRegex(transport.Unanswered, "redirect", msg=code):
                client.send(transport.create(ASKED))
            self.assertEqual((answers.opened, answers.fp.closed), (1, True), code)


class OwnTls(Offline):
    def test_it_verifies_the_host_by_a_context_of_its_own(self):
        # A default context replaced elsewhere in the process, as by one that verifies nothing, does not turn that off:
        # neither of the defaults is ever made. The default would also log session keys where SSLKEYLOGFILE says.
        made = AssertionError("a default context was made")
        with mock.patch.dict(os.environ, {"SSLKEYLOGFILE": os.devnull}), \
                mock.patch.object(transport.ssl, "_create_default_https_context", side_effect=made), \
                mock.patch.object(transport.ssl, "create_default_context", side_effect=made):
            handlers = transport.Live(HOST, KEY, 30).opener.handlers
        contexts = [h._context for h in handlers if isinstance(h, transport.urllib.request.HTTPSHandler)]
        self.assertEqual([(c.verify_mode, c.check_hostname, c.keylog_filename) for c in contexts],
                         [(transport.ssl.CERT_REQUIRED, True, None)])
        self.assertGreaterEqual(contexts[0].minimum_version, transport.ssl.TLSVersion.TLSv1_2)

    def test_it_loads_the_systems_certificates_to_verify_a_server(self):
        # With none loaded every host would be refused; with those of another purpose, none verified as a server.
        with mock.patch.object(transport.ssl.SSLContext, "load_default_certs", autospec=True) as loaded:
            handlers = transport.Live(HOST, KEY, 30).opener.handlers
        held = [h._context for h in handlers if isinstance(h, transport.urllib.request.HTTPSHandler)]
        loaded.assert_called_once_with(held[0], transport.ssl.Purpose.SERVER_AUTH)

    def test_the_connection_is_made_with_that_context(self):
        # The context held is the one the connection is opened with, not only one the handler keeps.
        given, real = [], Real(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")

        def connect(connection):
            given.append(connection._context)
            connection.sock = real
        client = transport.Live(HOST, KEY, 30)
        with mock.patch.object(transport._Connection, "connect", connect):
            client.send(transport.read(ID))
        held = [h._context for h in client.opener.handlers if isinstance(h, transport.urllib.request.HTTPSHandler)]
        self.assertEqual(len(given), 1)
        self.assertIs(given[0], held[0])


class BoundedAnswer(Offline):
    def test_an_answer_badly_framed_is_refused(self):
        # Azure frames each of its answers, chunked or with one length of digits alone. Any other answer, a body's or
        # an error's, could be read otherwise by another reader, or end only where its connection does, so that one
        # cut short is not told from one whole: it is refused before any of it is read.
        def headers(lines: bytes):
            return transport.http.client.parse_headers(io.BytesIO(b"Content-Type: application/json\r\n" + lines + b"\r\n"))

        made = []

        class Got(Answer):     # an answer with the headers as they were sent, and no frame of the fake's own
            def __init__(self, body: bytes = b""):
                super().__init__(body)
                self.headers = type(self).headers
                made.append(self)
        refused = (b"", b"Content-Length: 2\r\nContent-Length: 2\r\n", b"Content-Length: 2\r\ncontent-length: 3\r\n",
                   b"Content-Length: +2\r\n", b"Content-Length: 2x\r\n", b"Content-Length: 1_0\r\n",
                   b"Content-Length: \xb2\r\n", b"Content-Length: -1\r\n", b"Transfer-Encoding: gzip\r\n",
                   b"Transfer-Encoding: gzip, chunked\r\n", b"Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n",
                   b"Content-Length: 999\r\nTransfer-Encoding: chunked\r\n", b"Content-Length: 2\r\nTransfer-Encoding: gzip\r\n",
                   b"Content-Length: 2\r\nTransfer-Encoding: gzip, chunked\r\n", b"Content-Length: 00000000002\r\n",
                   b"Content-Length: %d\r\n" % (transport.LARGEST + 1), b"Content-Length: %s\r\n" % (b"9" * 5000),
                   b"Content-Length: 2\r\nno colon\r\nContent-Length: 3\r\n")
        for lines in refused:
            Got.headers = headers(lines)
            with self.assertRaisesRegex(transport.Unanswered, "refused, not read", msg=lines):
                live(Capture(b"{}", Got)).send(transport.read(ID))

            class Error:
                def open(self, fullurl, data=None, timeout=None, lines=lines):
                    raise transport.urllib.error.HTTPError(fullurl.full_url, 500, "x", headers(lines), Got(b"{}"))
            with self.assertRaisesRegex(transport.Unanswered, "refused, not read", msg=lines):
                live(Error()).send(transport.read(ID))
        self.assertEqual(len(made), 2 * len(refused))
        self.assertEqual([got.asked for got in made], [[]] * len(made))
        for lines in (b"Content-Length: 2\r\n", b"content-length: 2\r\n", b"Transfer-Encoding: chunked\r\n",
                      b"Transfer-Encoding: Chunked\r\n", b"Content-Length: 0000000002\r\n"):
            Got.headers = headers(lines)
            self.assertEqual(live(Capture(b"{}", Got)).send(transport.read(ID))["body"], {}, lines)

            class Fault:
                def open(self, fullurl, data=None, timeout=None, lines=lines):
                    raise transport.urllib.error.HTTPError(fullurl.full_url, 500, "x", headers(lines), Got(b"{}"))
            self.assertEqual(live(Fault()).send(transport.read(ID))["status"], 500, lines)
        # So too through http.client's own reader.
        for status in (b"200 OK", b"500 x"):
            for lines in refused[-7:]:
                with self.assertRaisesRegex(transport.Unanswered, "refused, not read", msg=lines):
                    live(Real(b"HTTP/1.1 %s\r\n%s\r\n2\r\n{}\r\n0\r\n\r\n" % (status, lines))).send(transport.read(ID))
            for lines, body in ((b"Content-Length: 2\r\n", b"{}"), (b"Transfer-Encoding: chunked\r\n", b"2\r\n{}\r\n0\r\n\r\n")):
                got = live(Real(b"HTTP/1.1 %s\r\nContent-Type: application/json\r\n%s\r\n%s" % (status, lines, body)))
                self.assertEqual(got.send(transport.read(ID))["body"], {}, lines)

    def test_a_connection_is_read_no_further_than_an_answer_may_hold(self):
        # A chunk's size of -1, or a trailer without end, reads no more than the bound and a frame's allowance.
        cap = transport.LARGEST + transport.FRAMING
        self.assertEqual(transport.FRAMING, 64 * 1024)
        line = b"x: " + b"y" * 60000 + b"\r\n"
        for status in (b"200 OK", b"500 x"):
            for body in (b"-1\r\n" + b"x" * (cap + 10), b"2\r\n{}\r\n0\r\n" + line * (cap // len(line) + 2)):
                head = b"HTTP/1.1 %s\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n" % status
                opener = Real(head + body)
                with self.assertRaises(transport.Unanswered, msg=(status, body[:2])):
                    live(opener).send(transport.read(ID))
                self.assertLessEqual(opener.wire.tell(), len(head) + cap)
        for take in (lambda c: c.read(), lambda c: c.read(transport.CHUNK), lambda c: c.readline(),
                     lambda c: c.readline(70000), lambda c: c.readinto(bytearray(transport.CHUNK))):
            wire = io.BytesIO(b"x" * (cap + 10))
            capped = transport._Capped(wire)
            with self.assertRaises(transport.Unanswered):
                while take(capped):
                    pass
            self.assertEqual(wire.tell(), cap)
        # A chunk's size is hex digits alone, and an answer that ends before the line that closes its last chunk's
        # trailer is cut short: http.client would read both as whole.
        head = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n"
        for body in (b"0x2\r\n{}\r\n0\r\n\r\n", b"+2\r\n{}\r\n0\r\n\r\n", b" 2\r\n{}\r\n0\r\n\r\n", b"2_0\r\n{}\r\n0\r\n\r\n",
                     b"-1\r\n{}\r\n0\r\n\r\n", b"2\r\n{}\r\n0\r\n", b"2\r\n{}\r\n0\r\nx: y", b"2\r\n{}\r\n0"):
            with self.assertRaises(transport.Unanswered, msg=body):
                live(Real(head + body)).send(transport.read(ID))
        for body in (b"2;e=1\r\n{}\r\n0\r\n\r\n", b"02\r\n{}\r\n0\r\n\r\n", b"1\r\n{\r\n1\r\n}\r\n0\r\nx: y\r\n\r\n",
                     b"00000002;e;f=g\r\n{}\r\n0;e\r\n\r\n"):
            self.assertEqual(live(Real(head + body)).send(transport.read(ID))["body"], {}, body)
        # Each chunk's data ends in CRLF, which http.client tosses unread; an extension is a name, or a name and a value,
        # of tokens; a trailer's line is a field; and a size is of eight hex digits at most, as "0_2" is not.
        for body in (b"2\r\n{}XX0\r\n\r\n", b"2\r\n{}\r0\r\n\r\n", b"2;=v\r\n{}\r\n0\r\n\r\n", b"2; e\r\n{}\r\n0\r\n\r\n",
                     b"2\r\n{}\r\n0\r\nno colon\r\n\r\n", b"000000002\r\n{}\r\n0\r\n\r\n", b"0_2\r\n{}\r\n0\r\n\r\n"):
            with self.assertRaises(transport.Unanswered, msg=body):
                live(Real(head + body)).send(transport.read(ID))
        # The cap holds from the first byte, so that an extension's bytes count, and interim answers too, which
        # http.client passes over for as long as they come, here through the transport's own connection.
        interim = b"HTTP/1.1 100 Continue\r\nx: " + b"y" * 60000 + b"\r\n\r\n"
        for raw in (head + (b"1;" + b"e" * 60000 + b"\r\nx\r\n") * 200, interim * (cap // len(interim) + 2) + head):
            real = Real(raw + b"2\r\n{}\r\n0\r\n\r\n")
            with wired(real), self.assertRaises(transport.Unanswered):
                transport.Live(HOST, KEY, 30).send(transport.read(ID))
            self.assertLessEqual(real.wire.tell(), cap)
        real = Real(interim + head + b"2\r\n{}\r\n0\r\n\r\n")
        with wired(real):
            self.assertEqual(transport.Live(HOST, KEY, 30).send(transport.read(ID))["body"], {})
        self.assertTrue(real.sent[0].startswith(b"GET /openai/v1/responses/%s HTTP/1.1\r\n" % ID.encode()))
        # An answer that reaches the cap exactly is read; one byte more is refused.
        at = b"400000\r\n\"" + b"a" * (transport.LARGEST - 2) + b"\"\r\n0\r\n"
        pad = cap - len(head) - len(at) - len(b"x: \r\n" * 2 + b"\r\n")
        for more, read in ((b"", transport.LARGEST - 2), (b"a", None)):
            body = at + b"x: " + b"a" * (pad // 2) + b"\r\nx: " + b"a" * (pad - pad // 2) + more + b"\r\n\r\n"
            if read is None:
                with self.assertRaises(transport.Unanswered):
                    live(Real(head + body)).send(transport.read(ID))
            else:
                self.assertEqual((len(head + body), len(live(Real(head + body)).send(transport.read(ID))["body"])), (cap, read))
        # An answer of http.client's own response, not capped from its first byte, is refused; one of a stand-in is
        # capped as a whole. Headers cut short before the line that closes them, which http.client takes as whole, are
        # refused.
        for status in (b"200 OK", b"500 x"):
            raw = b"HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}" % status
            with self.assertRaisesRegex(transport.Unanswered, "own response"):
                live(Real(raw, transport.http.client.HTTPResponse)).send(transport.read(ID))
            with self.assertRaisesRegex(transport.Unanswered, "closes them"):
                live(Real(raw[:-4])).send(transport.read(ID))

    def test_an_answer_over_four_mebibytes_is_refused(self):
        # An answer at the bound, four mebibytes, is kept; one byte over is refused, never cut short.
        self.assertEqual(transport.LARGEST, 4 * 1024 * 1024)
        at = b'"' + b"a" * (transport.LARGEST - 2) + b'"'
        self.assertEqual(len(live(Capture(at)).send(transport.read(ID))["body"]), transport.LARGEST - 2)
        class Chunked(Answer):
            headers = dict(Answer.headers, **{"Transfer-Encoding": "chunked"})
        # One that says a length over the bound is not read; one chunked is read a chunk at a time, never the whole of
        # what is sent, read to be refused, and capped as a whole, a stand-in's too.
        for answer, asked in ((Answer, []), (Chunked, [transport.CHUNK] * 4 + [transport.FRAMING])):
            opener = Capture(at + b" ", answer)
            with self.assertRaises(transport.Unanswered):
                live(opener).send(transport.read(ID))
            self.assertEqual(opener.answers[0].asked, asked, answer.__name__)
            self.assertTrue(all(0 < n <= 1024 * 1024 for n in opener.answers[0].asked), answer.__name__)
        class Large:
            def open(self, fullurl, data=None, timeout=None):
                raise transport.urllib.error.HTTPError(fullurl.full_url, 500, "x", {"Transfer-Encoding": "chunked"},
                                                   io.BytesIO(b"x" * (transport.LARGEST + 1)))
        with self.assertRaises(transport.Unanswered) as refused:
            live(Large()).send(transport.create(ASKED))
        self.assertIsNone(refused.exception.__context__)

    def test_an_answer_cut_short_or_of_another_length_is_refused(self):
        # Azure out of reach, or an answer cut short while it is read, a body's or an error's, is refused and never
        # another exception.
        class Short:
            def open(self, *a, **k):
                raise transport.http.client.IncompleteRead(b"")

        class Broken(io.BytesIO):
            def read(self, *a):
                raise transport.http.client.IncompleteRead(b"")

        class Error:
            def open(self, fullurl, data=None, timeout=None):
                raise transport.urllib.error.HTTPError(fullurl.full_url, 500, "x", {"Content-Length": "10"}, Broken())

        class Slow:
            def open(self, *a, **k):
                raise TimeoutError("timed out")
        for opener in (Short(), Error(), Slow()):
            with self.assertRaises(transport.Unanswered, msg=type(opener).__name__):
                live(opener).send(transport.create(ASKED))
        # An answer of more or fewer bytes than the length it said, a body's or an error's, is refused: they are counted
        # as read, never taken from the stream, which an error may not forward.
        def said(frame):
            class Said(Answer):
                headers = dict(Answer.headers, **frame)
            return Said

        class Cut:
            def __init__(self, length, body):
                self.length, self.body = length, body

            def open(self, fullurl, data=None, timeout=None):
                raise transport.urllib.error.HTTPError(fullurl.full_url, 500, "x", {"Content-Length": self.length},
                                                   io.BytesIO(self.body))
        for length, body in (("47", b'{"a"'), ("2", b"{} ")):
            for opener in (Capture(body, said({"Content-Length": length})), Cut(length, body)):
                with self.assertRaisesRegex(transport.Unanswered, "the length it said", msg=(length, body)):
                    live(opener).send(transport.read(ID))
        for frame in ({"Content-Length": "2"}, {"Transfer-Encoding": "chunked"}):
            self.assertEqual(live(Capture(b"{}", said(frame))).send(transport.read(ID))["body"], {})
        # http.client's own reader reads an answer to the length it said and no byte past it, which is never seen nor
        # kept; one shorter, which it hands over as though whole, is refused by the count of what was read.
        head = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n"
        opener = Real(head + b"{} and more")
        self.assertEqual((live(opener).send(transport.read(ID))["body"], opener.wire.tell()), ({}, len(head) + 2))
        with self.assertRaisesRegex(transport.Unanswered, "the length it said"):
            live(Real(head + b"{")).send(transport.read(ID))
        # An error Azure answers is an answer, with its status, bounded as any other: a rate limit says how long to wait.
        class Limited:
            def open(self, fullurl, data=None, timeout=None):
                raise transport.urllib.error.HTTPError(fullurl.full_url, 429, "x", {"Content-Type": "application/json",
                                                                               "Retry-After": "20", "Content-Length": "42"},
                                                   io.BytesIO(b'{"error": {"code": "rate_limit_exceeded"}}'))
        self.assertEqual(live(Limited()).send(transport.create(ASKED)),
                         {"status": 429, "headers": {"content-type": "application/json", "retry-after": "20"},
                          "body": {"error": {"code": "rate_limit_exceeded"}}})

    def test_a_waits_limit_is_whole_seconds_up_to_the_longest(self):
        # The seconds are its caller's, a whole number from one to the longest a step may wait on one request.
        self.assertEqual(transport.LONGEST, 20 * 60)
        live(seconds=1)
        for seconds in (0, -1, transport.LONGEST + 1, 1.5, "30", None, True):
            with self.assertRaises(transport.Unanswered, msg=repr(seconds)):
                transport.Live(HOST, KEY, seconds)
        opener = Capture()
        self.assertEqual(live(opener, seconds=transport.LONGEST).send(transport.read(ID))["status"], 200)
        self.assertEqual((opener.sent[0][0].get_method(), opener.sent[0][0].data, opener.sent[0][1]), ("GET", None, transport.LONGEST))

    def test_an_answer_that_trickles_ends_at_its_deadline(self):
        # A stand-in socket that takes or gives one byte a second, on a clock of its own.
        class Trickle:
            def __init__(self, raw: bytes, clock: list, takes: int = 1 << 20):
                self.raw, self.clock, self.takes, self.waits, self.sent, self.closed = raw, clock, takes, [], b"", False

            def settimeout(self, seconds):
                self.waits.append(seconds)

            def recv_into(self, b):
                if self.closed:
                    raise OSError("a closed socket is read")
                self.clock[0] += 1
                got, self.raw = self.raw[:1], self.raw[1:]
                b[:len(got)] = got
                return len(got)

            def send(self, data):
                self.clock[0] += 1
                self.sent += bytes(data[:self.takes])
                return min(len(data), self.takes)

            def close(self):
                self.closed = True

        raw = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"

        def asked(seconds: int, req, takes: int = 1 << 20):
            clock = [0]
            sock = Trickle(raw, clock, takes)
            with mock.patch.object(transport, "monotonic", lambda: clock[0]), \
                    mock.patch.object(transport.http.client.HTTPSConnection, "connect", lambda c: setattr(c, "sock", sock)):
                try:
                    return transport.Live(HOST, KEY, seconds).send(req), sock
                except transport.Unanswered as err:
                    return str(err), sock

        # Each send and read waits only the time left, and none begins once none is left: an answer of more bytes than
        # seconds is refused at its deadline, never read on, and its connection is closed.
        sent = len(b"GET /openai/v1/responses/%s HTTP/1.1\r\n" % ID.encode())
        got, sock = asked(30, transport.read(ID))
        self.assertIn("within the seconds", got)
        self.assertEqual(sock.waits, [30 - t for t in range(30)])
        self.assertTrue(sock.sent.startswith(b"GET ") and len(sock.sent) > sent and sock.closed)
        # Given time enough, the same trickle is read whole.
        got, sock = asked(transport.LONGEST, transport.read(ID))
        self.assertEqual((got["status"], got["body"], sock.raw, sock.closed), (200, {}, b"", True))
        # A request whose body the far end takes a byte at a time ends at its deadline too, before any answer is read.
        got, sock = asked(30, transport.create(ASKED), takes=1)
        self.assertIn("within the seconds", got)
        self.assertEqual((len(sock.sent), sock.raw, sock.closed), (30, raw, True))
        self.assertTrue(b"POST /openai/v1/responses HTTP/1.1\r\n".startswith(sock.sent))
        self.assertEqual(sock.waits, [30 - t for t in range(30)])
        # Each of the host's addresses is tried in the time left, none once none is left, and the handshake after it
        # is given only the time left then; none left is a refusal, and the socket made is closed.
        class Made:
            def __init__(self):
                self.waits, self.closed = [], False

            def settimeout(self, seconds):
                self.waits.append(seconds)

            def close(self):
                self.closed = True

        addresses = [(10, 1, 6, "", ("2001:db8::1", 443, 0, 0)), (2, 1, 6, "", ("192.0.2.1", 443))]
        streams = lambda *asked: addresses if asked == (HOST, 443, 0, transport.socket.SOCK_STREAM) else []
        for first, took, given_, waits in ((8, 10, [25, 17], [7]), (8, 17, [25, 17], []), (25, 1, [25], [])):
            clock, made, given = [0], Made(), []

            def connected(address, timeout, source=None, first=first, took=took):
                given.append((address, timeout))
                clock[0] += first if len(given) == 1 else took
                if len(given) == 1:
                    raise OSError("timed out")
                return made
            with mock.patch.object(transport, "monotonic", lambda: clock[0]), \
                    mock.patch.object(transport.socket, "getaddrinfo", streams), \
                    mock.patch.object(transport.http.client.socket, "create_connection", connected):
                connection = transport._Connection(HOST, timeout=30)
                clock[0] += 5
                if waits:
                    self.assertIs(connection._create_connection((HOST, 443), 30), made)
                else:
                    with self.assertRaisesRegex(transport.Unanswered, "within the seconds"):
                        connection._create_connection((HOST, 443), 30)
            self.assertEqual([t for _, t in given], given_)
            self.assertEqual([a for a, _ in given], [("2001:db8::1", 443), ("192.0.2.1", 443)][:len(given)])
            self.assertEqual((made.waits, made.closed), (waits, len(given) == 2 and not waits))
        # An address that cannot be reached at all is the error of the last one tried.
        unreached = mock.Mock(side_effect=[ConnectionRefusedError(), transport.socket.timeout()])
        with mock.patch.object(transport.socket, "getaddrinfo", streams), \
                mock.patch.object(transport.http.client.socket, "create_connection", unreached):
            with self.assertRaises(transport.socket.timeout):
                transport._Connection(HOST, timeout=30)._create_connection((HOST, 443), 30)


class BodyChecks(Offline):
    def refused(self, body: dict, words: str):
        opener = Capture()
        with self.assertRaisesRegex(transport.Unanswered, words) as held:
            live(opener).send(transport.create(body))
        self.assertEqual((held.exception.why, opener.sent), ("unbuilt", []))

    def test_a_member_named_by_other_than_text_is_not_sent(self):
        class Text(str):
            pass
        for key in (1, 1.5, True, None, Text("a")):
            for body in ({key: "a", "1": "b"}, {"a": {key: "b"}}, {"a": [({key: "b"},)]}):
                self.refused(body, "by other than text")

    def test_a_kind_of_dict_list_or_tuple_is_not_sent(self):
        class Dict(dict):
            pass

        class List(list):
            pass

        class Tuple(tuple):
            pass
        for held in (Dict(a=1), List([1]), Tuple((1,)), Dict(), List(), Tuple()):
            for body in ({"a": held}, {"a": [held]}, {"a": {"b": (held,)}}):
                self.refused(body, "a kind of dict, list or tuple")

    def test_a_body_of_more_values_than_the_limit_is_not_sent(self):
        # The body and its list are two of the values.
        self.assertEqual(transport.WALK, 100000)
        opener = Capture()
        live(opener).send(transport.create({"a": [0] * (transport.WALK - 2)}))
        self.assertEqual(len(opener.sent), 1)
        self.refused({"a": [0] * (transport.WALK - 1)}, "more than 100000 values")
        # One that holds a container many times over is counted at each place, before JSON writes it out.
        many = [0]
        for _ in range(40):
            many = [many, many]
        self.refused({"a": many}, "more than 100000 values")


class FailureCodes(Offline):
    def why(self, opener=None, req=None) -> str:
        with self.assertRaises(transport.Unanswered) as held:
            live(opener).send(transport.read(ID) if req is None else req)
        return held.exception.why

    def raising(self, err) -> str:
        opener = mock.Mock()
        opener.open.side_effect = err
        return self.why(opener)

    def test_each_failure_has_its_code(self):
        head = b"HTTP/1.1 200 OK\r\n"
        said = {
            "redirect": lambda: self.raising(transport.urllib.error.HTTPError("https://x", 302, "x", {}, io.BytesIO())),
            "unbuilt": lambda: self.why(req={"act": "upload", "id": None, "body": ASKED}),
            "framing": lambda: self.why(Real(head + b"\r\n{}")),
            "too_large": lambda: self.why(Real(head + b"Content-Length: %d\r\n\r\n" % (transport.LARGEST + 1))),
            "timeout": lambda: self.raising(TimeoutError("x")),
            "cut": lambda: self.raising(ConnectionResetError("x")),
            "broken": lambda: self.raising(OSError("x")),
        }
        for code, failed in said.items():
            self.assertEqual(failed(), code)
        with self.assertRaises(transport.Unanswered) as held:
            transport.Live("example.com", KEY, 30)
        self.assertEqual(held.exception.why, "config")
        self.assertEqual(set(said) | {"config"}, set(transport.WHYS))

    def test_a_setting_refused_is_config(self):
        for host, key, seconds in (("example.com", KEY, 30), (HOST, "", 30), (HOST, KEY, 0)):
            with self.assertRaises(transport.Unanswered) as held:
                transport.Live(host, key, seconds)
            self.assertEqual(held.exception.why, "config")

    def test_a_timeout_is_never_reported_as_broken(self):
        # Every timeout is an OSError too, on its own or as the reason of urllib's error.
        for err in (TimeoutError("x"), transport.socket.timeout("x")):
            self.assertIsInstance(err, OSError)
            self.assertEqual(self.raising(err), "timeout")
            self.assertEqual(self.raising(transport.urllib.error.URLError(err)), "timeout")
        with mock.patch.object(transport, "monotonic", side_effect=[0, 31]), self.assertRaises(transport.Unanswered) as held:
            transport._Timed(mock.Mock(), transport.monotonic() + 30).sendall(b"x")
        self.assertEqual(held.exception.why, "timeout")

    def test_a_connection_that_ended_is_cut_and_any_other_fault_is_broken(self):
        for err in (ConnectionResetError(), BrokenPipeError(), transport.http.client.IncompleteRead(b""),
                    transport.http.client.RemoteDisconnected(), transport.ssl.SSLEOFError(), transport.ssl.SSLZeroReturnError()):
            self.assertEqual(self.raising(err), "cut", repr(err))
            self.assertEqual(self.raising(transport.urllib.error.URLError(err)), "cut", repr(err))
        for err in (OSError(), ValueError(), TypeError(), RecursionError(), transport.ssl.SSLError(),
                    transport.urllib.error.URLError("timed out")):
            self.assertEqual(self.raising(err), "broken", repr(err))

    def test_a_code_not_listed_is_not_copied(self):
        for why in (KEY, None, ["cut"], type("Text", (str,), {})("cut")):
            self.assertEqual(self.raising(transport.Unanswered("x", why=why)), "unnamed")
        self.assertEqual(transport.Unanswered("x").why, "unnamed")


class AnswerChecks(Offline):
    def answered(self, body: bytes, **headers) -> dict:
        class Given(Answer):
            pass
        Given.headers = {"Content-Type": "application/json", **{k.replace("_", "-"): v for k, v in headers.items()}}
        return live(Capture(body, Given)).send(transport.read(ID))

    def test_a_number_json_does_not_have_leaves_the_answer_text(self):
        for number in ("NaN", "Infinity", "-Infinity", "1e999", "-1e999", "9" * 64, "-" + "9" * 64):
            for text in ('{"a": %s}' % number, '[[%s]]' % number):
                self.assertEqual(self.answered(text.encode())["body"], text)
        for number in ("1e308", "9" * 63, "-" + "9" * 63):
            self.assertEqual(self.answered(b'{"a": %s}' % number.encode())["body"], {"a": json.loads(number)})

    def test_json_under_another_type_is_text(self):
        for kind in ("text/plain", "text/html; x=application/json", "application/jsonx", "application/json-seq",
                     "xapplication/json", "application/x+jsonp", ""):
            self.assertEqual(self.answered(b'{"a": 1}', Content_Type=kind)["body"], '{"a": 1}', kind)
        for kind in ("application/json", "Application/JSON; charset=utf-8", "application/problem+json"):
            self.assertEqual(self.answered(b'{"a": 1}', Content_Type=kind)["body"], {"a": 1}, kind)

    def test_an_answer_that_is_not_utf_8_is_text(self):
        self.assertEqual(self.answered(b'{"a": "\xff"}')["body"], '{"a": "\ufffd"}')
        self.assertEqual(self.answered('{"a": "é"}'.encode())["body"], {"a": "é"})
        self.assertEqual(self.answered('{"a": 1}'.encode("utf-16"))["body"][:2], "\ufffd\ufffd")

    def test_a_header_over_long_or_not_printable_ascii_is_not_kept(self):
        self.assertEqual(transport.HEADER, 100)
        self.assertEqual(self.answered(b"{}", Retry_After="7" * 100)["headers"]["retry-after"], "7" * 100)
        for value in ("7" * 101, "7\x00", "7\t", "\xb2"):
            self.assertEqual(self.answered(b"{}", Retry_After=value)["headers"], {"content-type": "application/json"})
        # A type not kept is no type of JSON's, so its body is text.
        kind = "application/json; x=" + "a" * 81
        self.assertEqual(self.answered(b"{}", Content_Type=kind), {"status": 200, "headers": {}, "body": "{}"})
        self.assertEqual(self.answered(b"{}", Content_Type=kind[:-1])["body"], {})


class NothingNamed(Offline):
    def test_the_key_is_one_word_given_by_the_caller(self):
        # The key is one word of printable ASCII, given by the caller; nothing is read from the environment.
        class Text(str):        # text of another class, which could write itself as another key
            pass
        for key in ("", " ", "a b", "a\nb", "a\rb", "a\tb", "a\x00b", "a\x7fb", "\x1b", "kéy", "k\u00b2", None, 7, b"key",
                    Text(KEY)):
            with self.assertRaises(transport.Unanswered, msg=repr(key)):
                transport.Live(HOST, key, 30)
        with mock.patch.dict(os.environ, {"ADVISORY_AZURE_KEY": "e" * 32, "AZURE_OPENAI_API_KEY": "e" * 32}):
            for key in ("", None):
                with self.assertRaises(transport.Unanswered, msg=repr(key)):
                    transport.Live(HOST, key, 30)
            opener = Capture()
            live(opener).send(transport.read(ID))
            self.assertEqual(opener.sent[0][0].get_header("Api-key"), KEY)

    def test_no_refusal_names_the_key_or_the_host(self):
        # No refusal names the key, the host or the address, and none is chained to an error that does.
        secret = "s3cr3t-" + "k" * 20

        class Down:
            def open(self, fullurl, data=None, timeout=None):
                raise transport.urllib.error.URLError("no route to %s with %s" % (fullurl.full_url, secret))
        with self.assertRaises(transport.Unanswered) as refused:
            live(Down(), key=secret).send(transport.create(ASKED))
        for text in (str(refused.exception), repr(refused.exception.__cause__), repr(refused.exception.__context__)):
            self.assertNotIn(secret, text)
            self.assertNotIn(HOST, text)
        self.assertNotIn(secret, repr(live(key=secret)))
        # Every refusal is raised from nothing, so that neither the key nor the host rides along as its context or its
        # cause: of a read of the answer that fails, and of a request that cannot be encoded.
        class Torn(Answer):
            def read(self, size=-1):
                raise ConnectionResetError("reset by %s with %s" % (HOST, secret))
        for opener, req in ((Capture(answer=Torn), transport.read(ID)), (Capture(), transport.create({"a": {1}})),
                            (Capture(), transport.create({"a": float("inf")}))):
            with self.assertRaises(transport.Unanswered, msg=req) as refused:
                live(opener, key=secret).send(req)
            self.assertTrue(refused.exception.__context__ is None or refused.exception.__suppress_context__, req)
            self.assertIsNone(refused.exception.__cause__, req)
        # A request is written inside the path that refuses, and no refusal holds as its context an error its caller was
        # handling when it called, which may hold the key too.
        try:
            raise KeyError(secret)
        except KeyError:
            for opener, req in ((Refuses(), {"act": "read", "id": "../x", "body": None}), (Down(), transport.create(ASKED)),
                                (Capture(), transport.create({"a": {1}}))):
                with self.assertRaises(transport.Unanswered, msg=req) as refused:
                    live(opener, key=secret).send(req)
                self.assertIsNone(refused.exception.__context__, req)

    def test_a_host_not_reached_is_not_named(self):
        for failed in (ConnectionRefusedError("no route to %s" % HOST), transport.socket.timeout(), transport.ssl.SSLError(),
                       transport.Unanswered("an answer not whole within the seconds its wait was given")):
            with mock.patch.object(transport.http.client.HTTPSConnection, "connect", mock.Mock(side_effect=failed)):
                with self.assertRaises(transport.Unreached) as refused:
                    transport.Live(HOST, KEY, 30).send(transport.create(ASKED))
            self.assertNotIn(HOST, str(refused.exception))
            self.assertIsNone(refused.exception.__context__)
        # Once connected, what fails is not: a request written may be billed, whether or not it was answered.
        for raw in (b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 9\r\n\r\n{}", b""):
            with wired(Real(raw)), self.assertRaises(transport.Unanswered) as refused:
                transport.Live(HOST, KEY, 30).send(transport.create(ASKED))
            self.assertIs(type(refused.exception), transport.Unanswered)
        with self.assertRaises(transport.Unanswered) as refused:
            live(Refused()).send(transport.create(ASKED))
        self.assertIs(type(refused.exception), transport.Unanswered)

    def test_no_refused_setting_is_named(self):
        # The host, the key and the seconds a caller is refused for are not repeated to it.
        for host, key, seconds in ((HOST + ".example.com", KEY, 30), (HOST, KEY + " x", 30), (HOST, KEY, 0)):
            with self.assertRaises(transport.Unanswered) as refused:
                transport.Live(host, key, seconds)
            for text in (str(refused.exception), repr(refused.exception)):
                self.assertNotIn(HOST, text)
                self.assertNotIn(KEY, text)


if __name__ == "__main__":
    unittest.main()
