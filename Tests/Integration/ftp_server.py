import os
import sys

from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.servers import FTPServer


authorizer = DummyAuthorizer()
authorizer.add_user("ftpuser", "test-password", "/srv/ftp", perm="elradfmw")

handler = FTPHandler
if sys.argv[1] == "explicit":
    handler = TLS_FTPHandler
    handler.certfile = "/tmp/server.pem"
    handler.keyfile = "/tmp/server.key"
    handler.tls_control_required = True
    handler.tls_data_required = True

handler.authorizer = authorizer
handler.masquerade_address = "127.0.0.1"
handler.passive_ports = [int(os.environ["PASSIVE_PORT"])]
FTPServer(("0.0.0.0", 21), handler).serve_forever()
