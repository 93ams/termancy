//! Fuzz tests of what `termancy cli generate` reads: whatever a description holds, it is
//! refused, or what is written for it is Zig (`emit.checked`). A test root of their own, which
//! needs `std`, `cfg`, and `sys`: `zig build fuzz --fuzz` explores them from the seeds below, and
//! `zig build unit` replays those.

const std = @import("std");
const testing = std.testing;
const openapi = @import("openapi.zig");
const services = @import("services.zig");
const proto = @import("proto.zig");

fn fuzzOpenApi(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const source = buffer[0..smith.slice(&buffer)];
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    _ = openapi.written(state.allocator(), source, "") catch |err| switch (err) {
        error.InvalidApi => {},
        else => return err,
    };
}

/// Read once as each protocol; the parser names a line of the file when it fails.
fn fuzzProto(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [8192]u8 = undefined;
    const source = buffer[0..smith.slice(&buffer)];
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var diagnostic: proto.Diagnostic = .{};
    _ = proto.parse(arena, source, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            try testing.expect(diagnostic.message.len > 0);
            const lines = std.mem.countScalar(u8, source, '\n') + 1;
            try testing.expect(diagnostic.line >= 1 and diagnostic.line <= lines);
        },
    };
    for ([_]services.Protocol{ .connect, .http, .grpc }) |protocol| {
        _ = services.written(arena, source, "", protocol) catch |err| switch (err) {
            error.InvalidApi => {},
            else => return err,
        };
    }
}

test "fuzz: OpenAPI" {
    try testing.fuzz({}, fuzzOpenApi, .{ .corpus = comptime inputs(&.{
        \\openapi: "3.1.0"
        \\info: { title: "A \"); @panic(", description: "x\ny" }
        \\servers: [ { url: "https://{h}/v1", variables: { h: { default: a.b } } } ]
        \\security: [ { k: [] } ]
        \\paths:
        \\  /a/{id}:
        \\    parameters: [ { name: id, in: path, required: true, schema: { type: integer } } ]
        \\    get:
        \\      operationId: get_a
        \\      tags: [ a ]
        \\      parameters:
        \\        - { name: help, in: query, schema: { type: array, items: { enum: [ a, A ] } } }
        \\        - { name: X-Y, in: header, schema: { type: string, default: "\\" } }
        \\      responses:
        \\        "200":
        \\          content: { application/json: { schema: { $ref: "#/components/schemas/A" } } }
        \\    post:
        \\      deprecated: true
        \\      requestBody:
        \\        content:
        \\          multipart/form-data:
        \\            schema: { properties: { f: { type: string, format: binary } } }
        \\      responses: { "204": { description: "" } }
        \\components:
        \\  securitySchemes: { k: { type: apiKey, in: header, name: X-Key } }
        \\  schemas:
        \\    A:
        \\      required: [ a ]
        \\      properties:
        \\        a: { type: [ string, "null" ] }
        \\        b: { $ref: "#/components/schemas/A" }
        \\        type: { allOf: [ { type: object }, { oneOf: [ { type: integer } ] } ] }
        \\        m: { type: object, additionalProperties: { type: number } }
        ,
        \\{"openapi":"3.0.0","paths":{"/":{"get":{"responses":{}}}}}
        ,
        \\openapi: 3.2.0
        \\security: [ { o: [ s ] }, { c: [] } ]
        \\paths: { /a: { get: {} }, /b: { get: { security: [ { c: [ t ] } ], tags: [ login ] } } }
        \\components:
        \\  securitySchemes:
        \\    o:
        \\      type: oauth2
        \\      flows:
        \\        authorizationCode: { authorizationUrl: "https://a/a", tokenUrl: "https://a/t",
        \\          scopes: { offline_access: x } }
        \\        deviceAuthorization: { deviceAuthorizationUrl: "https://a/d", tokenUrl: "https://a/t" }
        \\        clientCredentials: { tokenUrl: "https://a/m" }
        \\    c: { type: openIdConnect, openIdConnectUrl: "https://a/.well-known/openid-configuration" }
        ,
        \\swagger: "2.0"
        \\host: a.b
        \\basePath: /v
        \\schemes: [ http ]
        \\consumes: [ "*/*" ]
        \\securityDefinitions: { o: { type: oauth2, flow: accessCode, tokenUrl: "https://a.b/t" } }
        \\parameters: { b: { in: body, name: b, schema: { $ref: "#/definitions/A" } } }
        \\paths:
        \\  /a/{id}:
        \\    parameters: [ { in: path, name: id, type: array, collectionFormat: ssv } ]
        \\    get:
        \\      produces: [ text/plain ]
        \\      parameters: [ { in: query, name: q, type: array, items: { enum: [ a ] } } ]
        \\      responses: { 200: { schema: { type: file } } }
        \\    post: { parameters: [ { $ref: "#/parameters/b" } ] }
        \\    put:
        \\      schemes: [ https ]
        \\      consumes: [ multipart/form-data ]
        \\      parameters: [ { in: formData, name: f, type: file, required: true } ]
        \\definitions: { A: { properties: { a: { type: string, x-nullable: true } } } }
    }) });
}

test "fuzz: proto" {
    try testing.fuzz({}, fuzzProto, .{ .corpus = comptime inputs(&.{
        \\// A "); @panic(
        \\syntax = "proto3";
        \\package a.b;
        \\import public "google/protobuf/timestamp.proto";
        \\option (x).y = { a: 1 b { c: "d" 'e' } f: [ 1, -2.5e3 ] };
        \\/* Of */ service S {
        \\  rpc Get(M) returns (stream .a.b.M) {
        \\    option (google.api.http) = {
        \\      get: "/v1/{name=s/*/i/**}:go"
        \\      additional_bindings { post: "/v1" body: "*" }
        \\      additional_bindings: [ { get: "/v2/{m.name}" response_body: "m" }, { get: "/{" } ]
        \\    };
        \\  }
        \\  rpc Put(M) returns (M) { option (google.api.http) = { put: "/{m.name}" body: "m" }; };
        \\}
        \\message M {
        \\  reserved 5, 7 to max; reserved "z";
        \\  string name = 1 [json_name = "N", deprecated = true];
        \\  M m = 2;
        \\  oneof o { E help = 3; bytes b = 4; }
        \\  map<int32, M> by = 6;
        \\  optional google.protobuf.Timestamp at = 0x8;
        \\  repeated double d = 011;
        \\  enum E { option allow_alias = true; Z = 0; error = 0; A = -1; }
        \\}
        ,
        \\syntax = "proto2";
        \\message M {
        \\  required int32 a = 1 [default = 4];
        \\  optional group G = 2 { extensions 10 to 20; }
        \\  extend M { optional int32 x = 100; }
        \\}
        \\service S { rpc A(M) returns (M); }
        ,
        \\edition = "2023";
        \\message M {
        \\  string s = 1 [features.field_presence = LEGACY_REQUIRED];
        \\  M m = 536870911 [features = { message_encoding: DELIMITED }];
        \\}
        \\service S { rpc A(stream M) returns (stream M); }
    }) });
}

/// Seeds, as the fuzzer has them: each after its length, in 4 little-endian bytes.
fn inputs(docs: []const []const u8) []const []const u8 {
    var out: []const []const u8 = &.{};
    for (docs) |doc| {
        const len: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, doc.len));
        const input = len ++ doc[0..doc.len].*;
        out = out ++ .{&input};
    }
    return out;
}
