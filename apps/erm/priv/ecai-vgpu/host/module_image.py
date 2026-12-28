# SPDX-License-Identifier: Apache-2.0
"""Select an executable image. This is shared by preflight and the native JIT."""
import sys

FAT = bytes.fromhex("50ed55ba")
ELF = b'\x7fELF'


def lower_image(data, translate, Reject):
    if not data or len(data) > 32<<20:
        raise Reject('module size',200)
    multi = data.startswith(FAT)
    if multi:
        from fatbin import images
        try:
            choices = images(data)
        except ValueError as exc:
            raise Reject(str(exc),200) from exc
        except NotImplementedError as exc:
            raise Reject(str(exc),801) from exc
    elif data.startswith(ELF):
        choices = [('cubin',0,data)]
    else:
        choices = [('ptx',0,data.removesuffix(b'\0'))]
    rejected = []
    for kind,sm,src in choices:
        try:
            if kind == 'ptx':
                if b'\0' in src:
                    raise Reject('embedded NUL in PTX',200)
                source = src.decode('ascii')
            elif kind == 'cubin':
                from sass import to_ptx
                source,actual = to_ptx(src)
                if sm and sm!=actual:
                    raise Reject('fatbin architecture and cubin disagree',200)
                sm = actual
            else:
                raise Reject('unknown image type',801)
            result = translate(source)
            if multi or kind == 'cubin':
                print(f'ECAI selected {kind} sm_{sm}, {len(result[0])} entries',file=sys.stderr)
            return result
        except (ValueError,NotImplementedError,Reject,OverflowError) as err:
            if isinstance(err,Reject):
                problem = err
            else:
                code = 801 if isinstance(err,NotImplementedError) else (200 if kind=='cubin' else 218)
                problem = Reject(str(err)[:320],code)
            if not multi:
                raise problem
            rejected.append(f'{kind}/sm_{sm} {problem}')
    raise Reject('no usable fatbin image. '+' | '.join(rejected[:4]),801)
