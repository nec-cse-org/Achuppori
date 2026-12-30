"""Disposable document parser. No database, credentials, or network operations."""
import json
import sys

MAX_PIXELS = 16000000
# Phone cameras save up to 50 megapixels. JPEG can be decoded at a reduced size; other formats cannot.
MAX_JPEG_PIXELS = 51000000
# Progressive files keep the full image in memory, which the station does not have.
MAX_PROGRESSIVE_PIXELS = 25000000


def check_image_size(image):
    limit = MAX_PIXELS
    if image.format in ('JPEG', 'MPO'):
        limit = MAX_PROGRESSIVE_PIXELS if image.info.get('progressive') else MAX_JPEG_PIXELS
    if image.width * image.height > limit:
        raise ValueError(f'Image exceeds the {limit // 1000000} megapixel limit.')


def inspect(path, mime):
    if sys.platform != 'win32':
        import resource
        resource.setrlimit(resource.RLIMIT_AS, (512 * 1024 * 1024,) * 2)
        resource.setrlimit(resource.RLIMIT_CPU, (15, 15))
    if mime.startswith('preview:'):
        import fitz
        _, page, dpi, output = mime.split(':', 3)
        with fitz.open(path) as pdf:
            selected = pdf.load_page(max(0, min(int(page) - 1, len(pdf) - 1)))
            if selected.rect.width * selected.rect.height * (int(dpi) / 72) ** 2 > MAX_PIXELS:
                raise ValueError('Preview dimensions exceed limits.')
            from pathlib import Path
            Path(output).write_bytes(selected.get_pixmap(dpi=int(dpi)).tobytes('png'))
        return 1
    if mime == 'application/pdf':
        from pypdf import PdfReader
        from pypdf.generic import IndirectObject, DictionaryObject, ArrayObject
        reader = PdfReader(path, strict=True)
        if reader.is_encrypted:
            raise ValueError('Password-protected PDFs are not supported.')
        stack = [reader.trailer]
        seen = set()
        count = 0
        # Accessibility tags describe the text and are never executed. In long exported
        # PDFs they are most of the file, so they would use up the limit below.
        root = reader.trailer['/Root'].get_object()
        tags = root.raw_get('/StructTreeRoot') if '/StructTreeRoot' in root else None
        if isinstance(tags, IndirectObject):
            seen.add((tags.idnum, tags.generation))
        forbidden = {'/JS', '/JavaScript', '/AA', '/Launch', '/EmbeddedFiles',
                     '/RichMedia', '/XFA', '/SubmitForm', '/ImportData', '/GoToR'}
        while stack:
            value = stack.pop()
            if isinstance(value, IndirectObject):
                identity = (value.idnum, value.generation)
                if identity in seen:
                    continue
                seen.add(identity)
                value = value.get_object()
            if not isinstance(value, (DictionaryObject, ArrayObject)):
                continue
            count += 1
            if count > 200000:
                raise ValueError('PDF structure exceeds the processing limit.')
            if isinstance(value, DictionaryObject):
                if forbidden.intersection(value.keys()) or str(value.get('/S', '')) in forbidden:
                    raise ValueError('PDF contains active content. Export a flattened PDF before uploading.')
                stack.extend(value.values())
            else:
                stack.extend(value)
        pages = len(reader.pages)
        if not 1 <= pages <= 1000:
            raise ValueError('PDF must contain between 1 and 1000 pages.')
        for page in reader.pages:
            if not 0 < float(page.mediabox.width) <= 14400 or not 0 < float(page.mediabox.height) <= 14400:
                raise ValueError('PDF page dimensions exceed the processing limit.')
        return pages
    from PIL import Image
    Image.MAX_IMAGE_PIXELS = MAX_JPEG_PIXELS
    with Image.open(path) as img:
        check_image_size(img)
        img.verify()
    return 1



def restrict(workspace, word=False):
    """Confine this process, and with word=True the Word converter that replaces it."""
    if sys.platform == 'win32':
        return  # Development tests only; production runs Linux.
    import os, ctypes, ctypes.util, resource, platform
    if os.geteuid() == 0:
        raise RuntimeError('Document worker must run as a non-root identity.')
    # The converter reserves far more address space than it uses, so its data is limited instead.
    memory = resource.RLIMIT_DATA if word else resource.RLIMIT_AS
    resource.setrlimit(memory, (768 * 1024 * 1024,) * 2)
    resource.setrlimit(resource.RLIMIT_CPU, (50, 50) if word else (20, 20))
    resource.setrlimit(resource.RLIMIT_FSIZE, (100 * 1024 * 1024,) * 2)
    resource.setrlimit(resource.RLIMIT_NOFILE, (256, 256) if word else (64, 64))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    lib = ctypes.CDLL(ctypes.util.find_library('seccomp') or 'libseccomp.so.2')
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(38, 1, 0, 0, 0) != 0:
        raise RuntimeError('Cannot enable no_new_privs.')
    if platform.machine().lower() not in ('x86_64', 'aarch64', 'arm64'):
        raise RuntimeError('Unsupported document sandbox architecture.')
    # Landlock ABI 1 filesystem rights; unsupported kernels fail closed.
    class Ruleset(ctypes.Structure):
        _fields_ = [('handled_access_fs', ctypes.c_uint64)]
    class PathRule(ctypes.Structure):
        _fields_ = [('allowed_access', ctypes.c_uint64), ('parent_fd', ctypes.c_int32)]
    rights = (1 << 13) - 1
    rules = Ruleset(rights)
    fd = libc.syscall(444, ctypes.byref(rules), ctypes.sizeof(rules), 0)
    if fd < 0:
        raise RuntimeError('Landlock is required for document processing.')
    try:
        from pathlib import Path
        paths = [(str(workspace), rights)]
        read = (1 << 0) | (1 << 2) | (1 << 3)
        readable = {sys.prefix, sys.base_prefix, '/usr', '/lib', '/lib64', '/etc/fonts', '/etc/ld.so.cache', '/dev/urandom'}
        if word:
            readable |= {'/etc/libreoffice', '/var/cache/fontconfig'}
            paths.append(('/tmp', 1 << 9))  # Its local socket goes here; creating one is all this allows.
        for path in readable:
            if Path(path).exists():
                paths.append((path, read if Path(path).is_dir() else (1 << 2)))
        for path, access in paths:
            handle = os.open(path, os.O_PATH | os.O_CLOEXEC)
            try:
                rule = PathRule(access, handle)
                if libc.syscall(445, fd, 1, ctypes.byref(rule), 0) != 0:
                    raise RuntimeError('Cannot restrict document filesystem.')
            finally:
                os.close(handle)
        if libc.syscall(446, fd, 0) != 0:
            raise RuntimeError('Cannot activate document filesystem restriction.')
    finally:
        os.close(fd)
    lib.seccomp_init.restype = ctypes.c_void_p
    lib.seccomp_rule_add.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int, ctypes.c_uint]
    lib.seccomp_load.argtypes = [ctypes.c_void_p]
    lib.seccomp_release.argtypes = [ctypes.c_void_p]
    context = lib.seccomp_init(0x7fff0000)
    if not context:
        raise RuntimeError('Cannot initialize syscall filter.')
    try:
        # The converter is a separate program, uses threads and will not start without a local socket.
        allowed = ('execve', 'clone', 'clone3', 'socket', 'bind', 'listen', 'accept', 'accept4') if word else ()
        if word:
            class Argument(ctypes.Structure):
                _fields_ = [('index', ctypes.c_uint), ('compare', ctypes.c_int),
                            ('value', ctypes.c_uint64), ('mask', ctypes.c_uint64)]
            lib.seccomp_rule_add_array.argtypes = [
                ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int, ctypes.c_uint, ctypes.POINTER(Argument)]
            not_local = Argument(0, 1, 1, 0)  # The address family is not AF_UNIX.
            if lib.seccomp_rule_add_array(context, 0x50001, lib.seccomp_syscall_resolve_name(b'socket'), 1,
                                          ctypes.byref(not_local)) != 0:
                raise RuntimeError('Cannot install network restriction.')
        for name in ('socket', 'connect', 'bind', 'listen', 'accept', 'accept4', 'sendto', 'recvfrom',
                     'ptrace', 'execve', 'clone', 'clone3', 'execveat', 'fork', 'vfork', 'kill', 'tkill', 'tgkill', 'mount', 'umount2', 'bpf',
                     'process_vm_readv', 'process_vm_writev', 'open_by_handle_at', 'io_uring_setup'):
            if name in allowed:
                continue
            number = lib.seccomp_syscall_resolve_name(name.encode())
            if number >= 0 and lib.seccomp_rule_add(context, 0x50001, number, 0) != 0:
                raise RuntimeError('Cannot install syscall restriction.')
        if lib.seccomp_load(context) != 0:
            raise RuntimeError('Cannot activate syscall restrictions.')
    finally:
        lib.seccomp_release(context)


def sheet_groups(items):
    """Yield each copy in print order. Only consecutive duplex photos can share a sheet."""
    from itertools import groupby

    def sequence_key(item):
        photo = item.get('photo_sequence', item.get('is_image', False))
        if photo and item.get('sides', 'one-sided') != 'one-sided':
            return item['sides'], item.get('copies', 1)
        return None

    for key, run in groupby(items, sequence_key):
        if key is None:
            for item in run:
                for _ in range(item.get('copies', 1)):
                    yield [item]
        else:
            # Collate A,B,A,B so repeated sets start on fresh sheets.
            group = list(run)
            for _ in range(key[1]):
                yield group


# Portrait paper sizes in points.
PAPER_POINTS = {'a4': (210 * 72 / 25.4, 297 * 72 / 25.4), 'letter': (612, 792), 'legal': (612, 1008)}


def photo_page(item):
    """One page of the selected paper with the photo upright, fitted and centred."""
    import io
    from PIL import Image, ImageOps
    from pypdf import PdfReader, PdfWriter, Transformation

    Image.MAX_IMAGE_PIXELS = MAX_JPEG_PIXELS
    width, height = PAPER_POINTS.get(str(item.get('paper_size') or 'A4').lower(), PAPER_POINTS['a4'])
    orientation = item['orientation'].lower()
    with Image.open(item['path']) as image:
        check_image_size(image)
        if image.mode in ('1', 'P', 'PA'):
            image = image.convert('RGBA')  # Palette images cannot be resized smoothly.
        # Cap the source at 300 pixels per inch. The queue controls printer DPI. Shrinking
        # before anything else lets a large JPEG decode at a reduced size.
        box = (width, height) if image.width <= image.height else (height, width)
        image.thumbnail([round(side * 300 / 72) for side in box], Image.Resampling.LANCZOS, reducing_gap=1.0)
        # Phones store photos sideways with a rotation tag.
        image = ImageOps.exif_transpose(image)
        landscape = orientation == 'landscape' or (orientation == 'preserve' and image.width > image.height)
        if landscape:
            width, height = height, width
        if landscape != (image.width > image.height) and image.width != image.height:
            image = image.transpose(Image.Transpose.ROTATE_270)  # Clockwise, as merge turns PDF pages.
        if image.has_transparency_data:
            layer = image.convert('RGBA')
            image = Image.new('RGB', layer.size, 'white')
            image.paste(layer, mask=layer.getchannel('A'))
        buf = io.BytesIO()
        image.convert('RGB').save(buf, format='PDF', resolution=72, quality=92)
        scale = min(width / image.width, height / image.height)
        margins = (width - scale * image.width) / 2, (height - scale * image.height) / 2
    page = PdfWriter().add_page(PdfReader(buf).pages[0])
    page.add_transformation(Transformation().scale(scale).translate(*margins))
    page.mediabox.upper_right = page.cropbox.upper_right = (width, height)
    return page


def needs_rotation(page, orientation):
    # PDF rotation changes displayed dimensions without changing the media box.
    w, h = float(page.cropbox.width), float(page.cropbox.height)
    if page.rotation % 180:
        w, h = h, w
    return (orientation == 'landscape' and w < h) or (orientation == 'portrait' and w > h)


def merge(items, output):
    from pypdf import PdfReader, PdfWriter
    writer = PdfWriter()
    sources = {}
    any_duplex = any(d['sides'] in ('two-sided-long-edge', 'two-sided-short-edge', 'duplex') for d in items)
    for group in sheet_groups(items):
        if any_duplex and len(writer.pages) % 2:
            writer.add_blank_page()
        for item in group:
            orientation = item['orientation'].lower()
            duplex = item['sides'] in ('two-sided-long-edge', 'two-sided-short-edge', 'duplex')
            # Read each file once, however many copies it has.
            key = (str(item['path']), orientation)
            if key not in sources:
                sources[key] = [photo_page(item)] if item['is_image'] else PdfReader(item['path']).pages
            source_pages = sources[key]
            for number in [1] if item['is_image'] else item['pages'] or range(1, len(source_pages) + 1):
                if 1 <= number <= len(source_pages):
                    page = source_pages[number - 1]
                    if needs_rotation(page, orientation):
                        page.rotate(90)
                    writer.add_page(page)
                    if any_duplex and not duplex:
                        writer.add_blank_page()
                if len(writer.pages) > 2000:
                    raise ValueError('Too many output pages')
    if not writer.pages:
        raise ValueError('No selected pages')
    writer.write(output)
    return len(writer.pages)


def repair(path, output):
    """Rebuild a PDF whose index is damaged, as PDF viewers do. The caller inspects the result."""
    import fitz
    from pathlib import Path
    # A partly downloaded file has no end marker. Rebuilding it would lose pages unnoticed.
    if b'startxref' not in Path(path).read_bytes()[-2048:]:
        raise ValueError('PDF is incomplete.')
    with fitz.open(path, filetype='pdf') as pdf:
        pdf.save(output, garbage=1, deflate=True, use_objstms=1, encryption=fitz.PDF_ENCRYPT_KEEP)
        return len(pdf)


def process(request):
    operation = request['operation']
    if operation == 'repair':
        return repair(request['path'], request['output'])
    if operation == 'inspect':
        return inspect(request['path'], request['mime'])
    if operation == 'preview':
        return inspect(request['path'], f"preview:{request['page']}:{request['dpi']}:{request['output']}")
    if operation == 'merge':
        return merge(request['items'], request['output'])
    if operation == 'prepare':
        from pathlib import Path
        from pypdf import PdfReader
        path = request['path']
        settings = request['settings']
        image = Path(path).suffix.lower() != '.pdf'
        reader = None if image else PdfReader(path)
        total = 1 if image else len(reader.pages)
        if total > 2000:
            raise ValueError('Too many pages')
        raw = str(settings.get('pageRange') or settings.get('page_range') or 'all').lower().strip()
        pages = list(range(1, total + 1))
        if raw in ('odd', 'odds', 'even', 'evens'):
            pages = [p for p in pages if p % 2 == (1 if raw.startswith('odd') else 0)]
        elif raw not in ('all', 'all pages', 'none', '', '*'):
            chosen = set()
            for part in raw.split(','):
                bounds = part.strip().split('-')
                start = int(bounds[0]); end = int(bounds[-1])
                if start < 1 or end < start or end > total:
                    raise ValueError('Invalid page range')
                chosen.update(range(start, end + 1))
            pages = sorted(chosen)
        if not pages:
            raise ValueError('No selected pages')
        orientation = 'preserve' if settings.get('items') else settings.get('orientation', 'portrait')
        if reader and len(pages) == total and (orientation.lower() == 'preserve' or not any(
                needs_rotation(page, orientation.lower()) for page in reader.pages)):
            # Nothing to change. Rewriting a long PDF takes minutes on the station.
            import shutil
            shutil.copyfile(path, request['output'])
            return total
        return merge([{'path': path, 'is_image': image, 'pages': pages, 'copies': 1,
                       'paper_size': settings.get('paperSize') or settings.get('paper_size'),
                       'orientation': orientation, 'sides': 'one-sided'}], request['output'])
    raise ValueError('Unknown operation')


if __name__ == '__main__':
    from pathlib import Path
    manifest = Path(sys.argv[1]).resolve()
    try:
        request = json.loads(manifest.read_text())
        restrict(manifest.parent)
        result = process(request)
        (manifest.parent / 'result.json').write_text(json.dumps({'pages': result}))
    except Exception:
        sys.exit(1)
