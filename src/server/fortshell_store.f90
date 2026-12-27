module fortshell_store
    !! Documents as append-only operation logs under one data directory. A
    !! client sends numbered batches; a batch is acknowledged only after it is
    !! on disk, and a repeated batch is acknowledged again without being
    !! stored twice, so a client may resend until it sees the acknowledgement.
    use, intrinsic :: iso_fortran_env, only: int64
    use fortstd_status, only: status_t
    use fortstd_string, only: string_list_t
    use fortstd_system, only: file_t, file_info_t, file_open, file_close, file_info, &
        file_lock, file_read_all, file_sync, file_write_all, file_write_at, &
        folder_create, folder_list, CREATE_IF_MISSING, OPEN_READ_WRITE, OPEN_WRITE
    implicit none
    private

    public :: store_append, store_changes_dir, store_documents, store_init, store_list, store_read, &
        store_size, valid_id

    integer, parameter, public :: STORE_OK = 0, STORE_GAP = 1, STORE_IO = 2

    integer, parameter :: PRIVATE_FILE = int(o'600'), PRIVATE_FOLDER = int(o'700')

contains

    pure logical function valid_id(id)
        !! Document and client ids: 1 to 64 of a-z, 0-9 and '-'.
        character(len=*), intent(in) :: id

        valid_id = len(id) >= 1 .and. len(id) <= 64 .and. &
            verify(id, 'abcdefghijklmnopqrstuvwxyz0123456789-') == 0
    end function valid_id

    subroutine store_init(data, stat)
        character(len=*), intent(in) :: data
        integer, intent(out) :: stat

        call make_dir(data, stat)
        if (stat == 0) call make_dir(data//'/docs', stat)
        if (stat == 0) call make_dir(store_changes_dir(data), stat)
        if (stat == 0) call make_dir(data//'/sessions', stat)
    end subroutine store_init

    function store_changes_dir(data) result(dir)
        !! One file per document is rewritten here after each append, so an
        !! event stream can follow all documents through one directory watch.
        character(len=*), intent(in) :: data
        character(len=:), allocatable :: dir

        dir = data//'/changes'
    end function store_changes_dir

    subroutine store_append(data, doc, client, seq, batch, size, stat)
        !! Appends batch `seq` of `client` to document `doc`. Batches of one
        !! client are numbered from 1 without gaps. `size` is the log size
        !! after the batch. STORE_GAP means an earlier batch is missing.
        character(len=*), intent(in) :: data, doc, client, batch
        integer, intent(in) :: seq
        integer(int64), intent(out) :: size
        integer, intent(out) :: stat
        character(len=:), allocatable :: dir, record
        type(file_t) :: lock, log
        type(file_info_t) :: info
        type(status_t) :: status, closing
        integer :: last, ios

        size = -1
        stat = STORE_IO
        dir = data//'/docs/'//doc
        call make_dir(dir, ios)
        if (ios /= 0) return
        call file_open(lock, dir//'/lock', OPEN_READ_WRITE, status, CREATE_IF_MISSING, PRIVATE_FILE)
        if (.not. status%ok()) return
        call file_lock(lock, status)
        if (.not. status%ok()) then
            call file_close(lock, closing)
            return
        end if
        last = last_seq(dir, client)
        if (seq <= last) then
            size = store_size(data, doc)
            stat = STORE_OK
        else if (seq > last + 1) then
            size = store_size(data, doc)
            stat = STORE_GAP
        else
            record = client//' '//itoa(seq)//' '//itoa(len(batch))//achar(10)//batch//achar(10)
            call file_open(log, dir//'/log', OPEN_WRITE, status, CREATE_IF_MISSING)
            if (status%ok()) call file_info(log, info, status)
            if (status%ok()) call file_write_at(log, info%size, record, len(record, int64), status)
            if (status%ok()) call file_sync(log, status)
            call file_close(log, closing)
            if (status%ok()) status = closing
            if (status%ok()) call file_write_all(dir//'/client-'//client, itoa(seq), status)
            if (status%ok()) then
                size = store_size(data, doc)
                call file_write_all(store_changes_dir(data)//'/'//doc, itoa64(size), status)
                stat = STORE_OK
            end if
        end if
        call file_close(lock, closing)
    end subroutine store_append

    function store_size(data, doc) result(size)
        character(len=*), intent(in) :: data, doc
        integer(int64) :: size
        logical :: exists

        inquire (file=data//'/docs/'//doc//'/log', exist=exists, size=size)
        if (.not. exists) size = 0
    end function store_size

    subroutine store_read(data, doc, from, bytes, stat)
        !! The log of `doc` from byte offset `from` (0-based) to its end.
        character(len=*), intent(in) :: data, doc
        integer(int64), intent(in) :: from
        character(len=:), allocatable, intent(out) :: bytes
        integer, intent(out) :: stat
        integer(int64) :: size
        integer :: unit

        bytes = ''
        size = store_size(data, doc)
        stat = 0
        if (from < 0 .or. from > size) then
            stat = 1
            return
        end if
        if (size == from) return
        open (newunit=unit, file=data//'/docs/'//doc//'/log', access='stream', &
            form='unformatted', status='old', action='read', iostat=stat)
        if (stat /= 0) return
        bytes = repeat(' ', int(size - from))
        read (unit, pos=from + 1, iostat=stat) bytes
        close (unit)
    end subroutine store_read

    subroutine store_documents(data, ids)
        !! From the change files, one per document.
        character(len=*), intent(in) :: data
        type(string_list_t), intent(out) :: ids
        type(string_list_t) :: names
        type(status_t) :: status
        integer, allocatable :: kinds(:)
        integer :: k

        call folder_list(store_changes_dir(data), names, kinds, status)
        do k = 1, names%n
            if (valid_id(names%items(k)%s)) call ids%push(names%items(k)%s)
        end do
    end subroutine store_documents

    function store_list(data) result(json)
        !! {"docs":{"id":size,...}}
        character(len=*), intent(in) :: data
        character(len=:), allocatable :: json
        type(string_list_t) :: ids
        integer :: k

        call store_documents(data, ids)
        json = '{"docs":{'
        do k = 1, ids%n
            if (k > 1) json = json//','
            json = json//'"'//ids%items(k)%s//'":'//itoa64(store_size(data, ids%items(k)%s))
        end do
        json = json//'}}'
    end function store_list

    integer function last_seq(dir, client) result(seq)
        character(len=*), intent(in) :: dir, client
        character(len=:), allocatable :: text
        type(status_t) :: status
        integer :: ios

        seq = 0
        call file_read_all(dir//'/client-'//client, text, status)
        if (.not. status%ok()) return
        read (text, *, iostat=ios) seq
        if (ios /= 0) seq = 0
    end function last_seq

    subroutine make_dir(path, stat)
        character(len=*), intent(in) :: path
        integer, intent(out) :: stat
        type(status_t) :: status

        call folder_create(path, status, permissions=PRIVATE_FOLDER, parents=.true.)
        stat = merge(0, 1, status%ok())
    end subroutine make_dir

    pure function itoa(k) result(s)
        integer, intent(in) :: k
        character(len=:), allocatable :: s
        character(len=12) :: buf

        write (buf, '(i0)') k
        s = trim(buf)
    end function itoa

    pure function itoa64(k) result(s)
        integer(int64), intent(in) :: k
        character(len=:), allocatable :: s
        character(len=24) :: buf

        write (buf, '(i0)') k
        s = trim(buf)
    end function itoa64

end module fortshell_store
