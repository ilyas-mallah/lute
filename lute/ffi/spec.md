# C foreign function interface

## Summary

This proposes a C foreign function interface (FFI) for Lute. A script opens a shared library, describes its C types as Luau values, and calls it through libffi. `ffi` holds libraries, and `ffi.c` holds types, values and memory.

```luau
local ffi = require("@lute/ffi")
local c = ffi.c

-- typedef struct { int quot; int rem; } div_t;
local divT = c.struct({
	{ quot = c.int },
	{ rem = c.int },
}, "div_t")

-- div_t div(int numer, int denom);
local div = ffi.process:load("div", c.func(divT, c.int, c.int))

local d = div(17, 5)
print(d.quot:asNumber(), d.rem:asNumber()) -- 3 2
```

## Motivation

Lute reaches native code only through modules compiled into the runtime. A new binding needs a change to Lute and a new release, and Lute maintains it from then on. A helper program through `process.run` returns only after the child exits, so it can't keep a database open between calls.

Users have asked for native libraries in [#191](https://github.com/luau-lang/lute/issues/191), [#1047](https://github.com/luau-lang/lute/issues/1047), [#1185](https://github.com/luau-lang/lute/issues/1185) and [#1212](https://github.com/luau-lang/lute/issues/1212), for graphics, system APIs and Rust code. [#968](https://github.com/luau-lang/lute/pull/968) loaded compiled modules through `require`. It was closed in August 2026, with the expectation that Lute would keep exploring an FFI.

The hard part is lifetime, because C libraries keep pointers after a call returns. This design keeps memory alive for the pointers the runtime makes, and gives a binding one function, `c.attach`, for the pointers C keeps.

## Design

There are four public types. A `CType` describes a C type. A `CData` is a value of a C type in native memory. A `CAddress` is an address read from one. A `LibraryHandle` is a shared library or the running process.

The sections below define [types](#types), [values](#values), and [libraries and calls](#libraries-and-calls). Two sections then hold the rules that span them, [conversions](#conversions) and [lifetime](#lifetime). The type blocks are complete, and the definitions in `definitions/ffi` start from them. Edge cases of a single function go in its doc comment there, reviewed with the step that adds it.

### Types

The runtime computes struct layout and the calling convention from a `CType`, which a binding would otherwise write by hand for each platform.

```luau
--- A C type.
export type CType = {
	read tag: "void" | "primitive" | "pointer" | "array" | "struct" | "union" | "function" | "opaque",
	read size: number, -- in bytes
	read align: number,
	read isConst: boolean,
	ptr: (self: CType) -> CType,
	array: (self: CType, length: number) -> CType,
	const: (self: CType) -> CType,
}

--- A C function type. Each method returns a type whose calls also save that error code.
export type CFunctionType = CType & {
	captureErrno: (self: CFunctionType) -> CFunctionType,
	captureLastError: (self: CFunctionType) -> CFunctionType,
}

--- The primitive types.
export type CPrimitives = {
	read void: CType, read voidptr: CType, read bool: CType, read float: CType, read double: CType,
	read char: CType, read schar: CType, read short: CType, read int: CType, read long: CType,
	read uchar: CType, read ushort: CType, read uint: CType, read ulong: CType, read wchar_t: CType,
	read int8_t: CType, read int16_t: CType, read int32_t: CType, read int64_t: CType,
	read uint8_t: CType, read uint16_t: CType, read uint32_t: CType, read uint64_t: CType,
	read size_t: CType, read ssize_t: CType, read intptr_t: CType, read uintptr_t: CType,
}

--- The functions that build types.
export type CTypeConstructors = {
	read struct: (fields: { { [string]: CType } }, name: string?) -> CType,
	read union: (members: { { [string]: CType } }, name: string?) -> CType,
	read func: (result: CType, ...CType) -> CFunctionType,
	read opaque: (name: string) -> CType,
}
```

- `t:ptr()` is a pointer to `t`, `t:array(n)` is an array of `n` elements, and `t:const()` is `t` that cannot be written after construction.
- Struct fields and union members are a list of single-key tables, because a Luau table doesn't keep the order of its keys. The optional name only appears in error messages.
- `c.func` takes the result and then the parameters, in the order of a C declaration.
- `c.opaque` creates a type of unknown layout, such as `FILE`. Each call creates a distinct type, and only pointers to it are usable.
- Each tag adds its own read-only fields, such as `pointee` on a pointer, or `fields` with each field's offset on a struct.
- Two types are equal when their structure is. A struct's name does not count and its field names do.

### Values

Indexing a `CData` is zero-based and gives a view of the same storage, never a copy.

```luau
--- A value of a C type in native memory.
export type CData = setmetatable<{
	--- A view of an array or pointer element by index, or of a struct field or union member by name.
	[number | string]: any,

	asNumber: (self: CData) -> number,
	asBoolean: (self: CData) -> boolean,
	--- Copies bytes from a byte array or byte pointer.
	asString: (self: CData, length: number?) -> string,
	--- Stores `value` under the rules in "Conversions".
	write: (self: CData, value: any) -> (),
	--- The address an array starts at, or a pointer or function holds.
	address: (self: CData) -> CAddress,
	--- A pointer to this storage, or to the code of a function.
	ref: (self: CData) -> CData,
	isNull: (self: CData) -> boolean,
	--- A view of the pointed-to value.
	deref: (self: CData) -> CData,
	--- A pointer advanced by `n` elements.
	offset: (self: CData, n: number) -> CData,
}, { __call: (self: CData, ...any) -> any }>

--- An opaque address. The field exists only in the type.
export type CAddress = { read __address: never }

--- The functions of `c` that produce or take a `CData`.
export type CMemory = {
	read new: (t: CType, init: any?) -> CData,
	read string: (s: string) -> CData,
	read alloc: (n: number, element: CType?) -> CData,
	read cast: (v: number | CData, t: CType) -> CData,
	read equals: (a: CData, b: CData) -> boolean,
	read field: (v: CData, name: string) -> CData,
	read typeof: (v: CData) -> CType, read sizeof: (v: CData) -> number, read alignof: (v: CData) -> number,
	read toBuffer: (v: CData) -> buffer,
	read addressToBuffer: (a: CAddress) -> buffer, read addressFromBuffer: (b: buffer) -> CAddress,
}
```

- `c.new` allocates zeroed storage, then applies the initializer. `c.string` copies a Luau string into a null-terminated `char` array. `c.alloc` allocates `n` zeroed elements, or `n` bytes without an element type, and returns a pointer to them.
- `v.name = x`, `v[i] = x` and `v:write(x)` store through a view.
- Array indexing checks the declared length, and `#v` returns it. Pointer indexing is unchecked, since C pointers carry no length.
- `asNumber()` rounds a value beyond 2^53. `c.toBuffer` copies out the exact bytes.
- `asString()` stops at a null byte, at an array's end, or after `length` bytes.
- Methods hide a C field of the same name, and `c.field` still reaches it. For that reason only operations used on nearly every value are methods.
- Each operation returns a new `CData`, so a `CData` does not work as a table key. A `CAddress` does, since equal addresses are the same key.

```luau
local exponent = c.new(c.int)
-- double frexp(double x, int *exp);
local frexp = ffi.process:load("frexp", c.func(c.double, c.double, c.int:ptr()))
print(frexp(48, exponent:ref()), exponent:asNumber()) -- 0.75 6
```

### Libraries and calls

```luau
--- A shared library, or the symbols of the running process.
export type LibraryHandle = {
	read path: string,
	read kind: "dynamic" | "process",
	load: ((self: LibraryHandle, name: string, type: CType) -> CData)
		& ((self: LibraryHandle, types: { [string]: CType }) -> { [string]: CData }),
	isOpen: (self: LibraryHandle) -> boolean,
	close: (self: LibraryHandle) -> (),
}

--- The functions of `c` that read what a capturing call saved.
export type CErrno = {
	read errno: () -> number,
	read lastError: () -> number,
}

--- The type of `ffi`.
export type FFILibrary = {
	read open: (nameOrPath: string) -> LibraryHandle,
	read process: LibraryHandle,
	read pointerSize: number,
	read c: CPrimitives & CTypeConstructors & CMemory & CErrno & CLifetime,
}
```

`ffi.open("z")` expands a plain name to the platform's file name, such as `libz.so`. A path, or a name with a library extension, goes to the system loader unchanged. `lib:load` binds one function or data symbol, or several keyed by name. A missing library or symbol raises. After `close`, `load` raises, and the library unloads once the last symbol loaded from it is collected. `ffi.process` cannot be closed.

A call takes exactly the declared arguments, converts them under [conversions](#conversions), and keeps them alive until it returns. Calls are synchronous and block Lute's event loop.

| C result | Luau result |
| --- | --- |
| `void` | No value |
| `bool` | A boolean |
| `float`, `double`, and integers of 32 bits or fewer, except those below | A number |
| `long`, `ulong`, size and pointer-sized integers, 64-bit integers, pointers, structs | A `CData` |

`long` is a `CData` even where it has 32 bits, so a binding reads the same on every platform. 64-bit values stay `CData` because a Luau number is exact only to 2^53, and Luau [decided against](https://github.com/luau-lang/rfcs/pull/269) a 64-bit integer type.

`c.func` raises for an array parameter, which C declares as a pointer, and for an array or function result. It also raises for a union, or a struct holding one, passed by value, because libffi cannot classify it.

System APIs report failure through `errno`, which the runtime can overwrite before a script reads it. A call through `f:captureErrno()` therefore saves it on return, and `c.errno()` reads the last value saved in this VM. `f:captureLastError()` and `c.lastError()` do the same for `GetLastError()` on Windows.

### Conversions

These rules cover initializers, writes and call arguments. An implicit conversion raises rather than wraps, so a wrong value fails where the binding passes it.

| Target | Accepts |
| --- | --- |
| Primitive | A number or a boolean. An integer raises for a fraction, NaN, an infinity or a value out of range. A `float` rounds, and raises for a finite value beyond its range |
| Struct | A table that names every field and no others |
| Array | A table no longer than the array, or a string for a byte array. Construction zeroes what is left over, and a write leaves it unchanged |
| Union | No table. Write one member through its view |
| Any of the above | A `CData` of the same type, or a buffer of at least the same size, copied as raw bytes |
| Pointer | `nil`, a numeric address, a `CAddress`, a buffer, or a `CData` of the same pointee or element type. A pointer to const also takes the type without const. A `void*` takes any `CData`, and gets the storage address of one that isn't a pointer |
| `const char*` parameter | Also a Luau string. C gets the string's own bytes, valid until the call returns. What C keeps needs `c.string` |

Only `c.cast` wraps. A number cast to an integer type truncates toward zero, then wraps modulo 2^N for an N-bit type. Pointers cast to and from other pointers, integers and `bool`, and arrays and functions cast to pointers.

`==` compares primitives by value and pointers by address, and never raises, so `table.find` works on any list. It is false for structs, and for pairs that C would convert first, such as `int` with `uint`. A `CData` never equals a plain Luau value, so `v == 0` and `p == nil` are false. Use `v:asNumber()` and `p:isNull()`. `c.equals` compares structs and arrays by content.

### Lifetime

Memory from `c.new`, `c.string` and `c.alloc` belongs to the runtime. It counts toward the collector's pacing and is freed once no value keeps it alive.

| Value | Keeps alive |
| --- | --- |
| A result of `c.new`, `c.string` or `c.alloc` | The memory it allocated |
| A view: a field, a member, an element or `p:deref()` | The memory it was read from. Through a pointer, what that pointer keeps alive, or else the pointer itself, so a finalizer on the pointer waits for the view |
| A pointer from `:ref()`, `:offset(n)` or a cast | What a view through its source keeps alive |
| A pointer read from memory, returned by C or built from an address | Nothing |

Storing a pointer in memory, or passing it to C, keeps nothing alive. As in LuaJIT, the script keeps reachable what C or a stored pointer still uses. `c.new(labelT, { text = c.string("x") })` therefore leaves `text` dangling once the string is collected. Writing a different address into a pointer releases what it kept, so advance one with `p = p:offset(1)`, not with `p:write(p:offset(1))`.

A `CData` belongs to the VM that created it and cannot be passed to another one.

```luau
--- The functions of `c` that manage lifetime.
export type CLifetime = {
	read gc: (v: CData, fn: ((CData) -> ()) | CData | nil) -> CData,
	read attach: (value: CData, owner: CData, id: number?) -> number,
	read detach: (target: CData | number, owner: CData) -> (),
}
```

**Finalizers.** `c.gc(v, fn)` calls `fn`, a Luau or C function, once nothing keeps `v`'s memory alive, and returns `v`. `fn` gets a new value with the bytes `v` last held. `c.gc(v, nil)` removes the finalizer, so `free(c.gc(p, nil))` frees early.

- The collector only queues `fn`. Lute's scheduler runs it when the script yields, so `fn` may yield, and its errors are reported as those of any task.
- Before a VM closes, the runtime runs every finalizer left. `process.exit` ends the process without running them, as it skips other cleanup today ([#1345](https://github.com/luau-lang/lute/issues/1345)).
- A Luau `fn` that captures `v` keeps `v` alive until the VM closes.
- A finalizer belongs to one value. `c.gc` raises for a view, a function, a loaded symbol, or a pointer into runtime memory.

**Attached values.** `sqlite3_bind_text` with `SQLITE_STATIC` keeps the text until the statement is finalized or the parameter is bound again. The runtime can't see that pointer, so the binding calls `c.attach(value, owner, id)`, and `owner` keeps `value` alive.

- Attaching under an `id` in use releases what it held, so binding a parameter in a loop keeps one text per parameter. Without an `id` the runtime picks one, and returns it.
- What is attached is released after `owner`'s finalizer has returned, so the finalizer can still use it. This also holds when a VM closes.
- `c.detach` releases an id or a value at once, for when C has stopped using it.
- `c.attach` raises for a cycle, which could never be released.

## Examples

Each runs on its own with `ffi` and `c` from the summary.

### Opening a library

```luau
-- On Linux the plain name needs libz.so from the development package. "libz.so.1" needs only the library.
local zlib = ffi.open("z")
-- const char *zlibVersion(void);
local zlibVersion = zlib:load("zlibVersion", c.func(c.char:const():ptr()))
print(zlibVersion():asString()) -- the installed version, such as 1.3.1
```

### Handles, errno and finalizers

```luau
local fileT = c.opaque("FILE")
local cstr = c.char:const():ptr()
-- FILE *fopen(const char *path, const char *mode);
local fopen = ffi.process:load("fopen", c.func(fileT:ptr(), cstr, cstr):captureErrno())
-- FILE *tmpfile(void);
local tmpfile = ffi.process:load("tmpfile", c.func(fileT:ptr()))
-- int fclose(FILE *f);
local fclose = ffi.process:load("fclose", c.func(c.int, fileT:ptr()))
-- int setvbuf(FILE *f, char *buf, int mode, size_t size);
local setvbuf = ffi.process:load("setvbuf", c.func(c.int, fileT:ptr(), c.char:ptr(), c.int, c.size_t))

-- Failure comes back as a null pointer, and errno was saved right after the call.
local missing = fopen("/no/such/file", "r")
print(missing:isNull(), c.errno()) -- true 2

-- C uses buffer until fclose. Attached, it is freed only after the finalizer has returned.
local file = c.gc(tmpfile(), fclose)
local buffer = c.new(c.char:array(4096))
setvbuf(file, buffer, 0, c.sizeof(buffer)) -- mode 0 is _IOFBF
c.attach(buffer, file)
```

### Structs, arrays and out-parameters

```luau
local vec2T = c.struct({ { x = c.float }, { y = c.float } }, "Vec2")
local rectT = c.struct({ { min = vec2T }, { max = vec2T } }, "Rect")
local r = c.new(rectT, { min = { x = 0, y = 0 }, max = { x = 4, y = 3 } })
r.max.x = 5
print(r.max.x:asNumber(), r.max.y:asNumber()) -- 5 3

local arr = c.new(c.int:array(5), { 10, 20, 30, 40, 50 })
print(arr[4]:asNumber()) -- 50, and arr[5] raises
local p = c.cast(arr, c.int:ptr())
print(p[2]:asNumber(), p:offset(3):deref():asNumber()) -- 30 40, and p[5] reads past the array unchecked

-- long strtol(const char *s, char **end, int base);
local strtol = ffi.process:load("strtol", c.func(c.long, c.char:const():ptr(), c.char:ptr():ptr(), c.int))
local text = c.string("1234abc")
local rest = c.new(c.char:ptr()) -- the cell C writes the end pointer into
local value = strtol(text, rest:ref(), 10)
-- rest points into text and keeps nothing alive, so text must stay reachable.
print(value:asNumber(), rest:asString()) -- 1234 abc
```

## Drawbacks and safety

- **It is unsafe.** The checks catch mistakes in declarations and values. A wrong signature, a use after free or an unchecked pointer can still corrupt memory. A script that can use the FFI can do anything the process can, so any permission system for Lute ([#1376](https://github.com/luau-lang/lute/issues/1376)) has to be able to turn it off.
- **It adds a dependency.** libffi is built into Lute. A build option, `LUTE_ENABLE_FFI`, leaves out both libffi and the module. Whether it is on in release builds is Lute's decision.
- **The first types are loose.** A field reads as `any`, so a misspelled field fails at run time and not in `lute check`. Types that resolve fields and signatures come as the last step, because they rest on type functions. No Lute definition uses those today, and a checker regression ([luau#3194](https://github.com/luau-lang/luau/issues/3194)) already hit the draft of the strict types.
- **Reading element by element costs more than copying bytes.** Every view creates a userdata, so large arrays should cross as buffers.

## Alternatives

- **Compiled modules**, as in #968, give full speed and callbacks. Each binding then ships a binary per platform, built against Lute's ABI. The two don't exclude each other.
- **Only numbers, pointers and buffers**, as in Bun and Node.js. This is much smaller, but leaves struct layout and every lifetime to the script.
- **Parsing C declarations**, as in LuaJIT, needs a C parser in the runtime and gives the type checker nothing to work with.

## Out of scope

- Deferred for calls: callbacks, calls that don't block the event loop, varargs, other calling conventions, and finding a library shipped inside a package.
- Deferred for memory: packed structs, pointer bounds, arithmetic on `CData`, bulk memory helpers, finalizers on views, freeing runtime memory early, and handing it to C.
- Not planned: parsing headers, bitfields, `long double` and complex types.
- Two later additions could keep more alive without changing this interface. Tracking stored pointers needs collector support for cycles. An address registry would let a pointer from C into runtime memory find that memory.

## Steps

Each step is one PR with its own tests. Layout and calls are checked against a compiled C fixture.

| Step | Adds |
| --- | --- |
| 1. Types | `CType`, layout, equality |
| 2. Values | `CData`, construction, writes, conversions, equality, `CAddress` |
| 3. Access | Views, indexing, pointers, casts, unions |
| 4. Loader | Library handles and unloading |
| 5. Calls | `lib:load`, libffi calls, string arguments, errno |
| 6. Lifetime | `c.gc`, `c.string`, `c.attach`, `c.detach` |
| 7. Strict types | Field, element and signature types through type functions |
