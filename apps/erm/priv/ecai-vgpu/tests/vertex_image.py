# SPDX-License-Identifier: Apache-2.0
from fatbin_fixture import frame, record
from sass_fixture import vector
payload=frame(record(2,86,vector(b'double_xy',86)))
print(','.join(map(str,payload)))
