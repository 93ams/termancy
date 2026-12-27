// The Depot service of test/api/proto as others implement it: connect-go speaks gRPC and
// Connect, and vanguard turns REST calls into those by the protos' google.api.http rules.
// `run.sh` has each kind of client that termancy generates talk to it.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"

	"connectrpc.com/connect"
	"connectrpc.com/vanguard"
	"github.com/bufbuild/protocompile"
	_ "google.golang.org/genproto/googleapis/api/annotations"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protodesc"
	"google.golang.org/protobuf/reflect/protoreflect"
	"google.golang.org/protobuf/reflect/protoregistry"
	"google.golang.org/protobuf/types/descriptorpb"
	"google.golang.org/protobuf/types/dynamicpb"
)

type message = dynamicpb.Message

func main() {
	compiler := protocompile.Compiler{Resolver: protocompile.CompositeResolver{
		&protocompile.SourceResolver{ImportPaths: []string{os.Args[1]}},
		protocompile.ResolverFunc(func(path string) (protocompile.SearchResult, error) {
			file, err := protoregistry.GlobalFiles.FindFileByPath(path)
			return protocompile.SearchResult{Desc: file}, err
		}),
	}}
	compiled, err := compiler.Compile(context.Background(), "depot/v1/depot.proto")
	if err != nil {
		log.Fatal(err)
	}
	files, err := reread(compiled[0])
	if err != nil {
		log.Fatal(err)
	}
	depot, err := files.FindFileByPath("depot/v1/depot.proto")
	if err != nil {
		log.Fatal(err)
	}
	service := depot.Services().ByName("DepotService")
	item := depot.Messages().ByName("Item")
	list := depot.Messages().ByName("ListItemsResponse")

	newItem := func(json string) *message {
		m := dynamicpb.NewMessage(item)
		if err := protojson.Unmarshal([]byte(json), m); err != nil {
			log.Fatal(err)
		}
		return m
	}
	three := func(_ context.Context, r *connect.Request[message], s *connect.ServerStream[message]) error {
		for i := range 3 {
			if err := s.Send(newItem(fmt.Sprintf(`{"name":%q,"stock":%d}`, text(r.Msg, "parent"), i))); err != nil {
				return err
			}
		}
		return nil
	}

	mux := http.NewServeMux()
	handle := func(name protoreflect.Name, make func(path string, options ...connect.HandlerOption) *connect.Handler) {
		method := service.Methods().ByName(name)
		path := "/" + string(service.FullName()) + "/" + string(name)
		// As the generated code of connect-go has it, for calls by GET.
		idempotency := connect.IdempotencyUnknown
		if method.Options().(*descriptorpb.MethodOptions).GetIdempotencyLevel() ==
			descriptorpb.MethodOptions_NO_SIDE_EFFECTS {
			idempotency = connect.IdempotencyNoSideEffects
		}
		mux.Handle(path, make(path, connect.WithSchema(method), connect.WithIdempotency(idempotency),
			connect.WithRequestInitializer(func(_ connect.Spec, m any) error {
				*m.(*message) = *dynamicpb.NewMessage(method.Input())
				return nil
			})))
	}
	unary := func(name protoreflect.Name, answer func(*message) (*message, error)) {
		handle(name, func(path string, options ...connect.HandlerOption) *connect.Handler {
			return connect.NewUnaryHandler(path, func(_ context.Context, r *connect.Request[message]) (*connect.Response[message], error) {
				m, err := answer(r.Msg)
				if err != nil {
					return nil, err
				}
				return connect.NewResponse(m), nil
			}, options...)
		})
	}
	unary("GetItem", func(r *message) (*message, error) {
		if text(r, "name") == "shelves/1/items/gone" {
			return nil, connect.NewError(connect.CodeNotFound, errors.New("no such item: ünïcode, 100%"))
		}
		return newItem(`{"name":"` + text(r, "name") + `","stock":"-9223372036854775808",
			"sold":"18446744073709551615","picture":"AP/+gA==","state":"error",
			"madeAt":"2026-01-02T03:04:05.000006Z","shelfLife":"-1.500s","weight":"0",
			"extra":{"a":[1,null,"x"]},"labels":{"k":"v"},"partsBySlot":{"-1":{"name":"part"}},
			"price":{"currencyCode":"EUR","units":"3"},"inside":{},"ratio":0.1,"help":false,
			"past":["-1","0","9223372036854775807"]}`), nil
	})
	unary("ListItems", func(r *message) (*message, error) {
		m := dynamicpb.NewMessage(list)
		token := text(r, "page_token")
		items := m.Mutable(list.Fields().ByName("items")).List()
		items.Append(protoreflect.ValueOfMessage(newItem(`{"name":"after-` + token + `"}`)))
		if token == "" {
			m.Set(list.Fields().ByName("next_page_token"), protoreflect.ValueOfString("two"))
		}
		return m, nil
	})
	unary("UpdateItem", func(r *message) (*message, error) {
		return r.Get(r.Descriptor().Fields().ByName("item")).Message().Interface().(*message), nil
	})
	unary("MoveItem", func(r *message) (*message, error) {
		return newItem(fmt.Sprintf(`{"name":%q,"message":%q}`, text(r, "to_shelf"), text(r, "name"))), nil
	})
	for _, name := range []protoreflect.Name{"WatchItems", "TailItems"} {
		handle(name, func(path string, options ...connect.HandlerOption) *connect.Handler {
			return connect.NewServerStreamHandler(path, three, options...)
		})
	}
	handle("PutItems", func(path string, options ...connect.HandlerOption) *connect.Handler {
		return connect.NewClientStreamHandler(path, func(_ context.Context, s *connect.ClientStream[message]) (*connect.Response[message], error) {
			n := 0
			for s.Receive() {
				n++
			}
			return connect.NewResponse(newItem(fmt.Sprintf(`{"stock":%d}`, n))), s.Err()
		}, options...)
	})
	handle("SwapItems", func(path string, options ...connect.HandlerOption) *connect.Handler {
		return connect.NewBidiStreamHandler(path, func(_ context.Context, s *connect.BidiStream[message, message]) error {
			for {
				m, err := s.Receive()
				if errors.Is(err, io.EOF) {
					return nil
				} else if err != nil {
					return err
				}
				if err := s.Send(m); err != nil {
					return err
				}
			}
		}, options...)
	})

	transcoder, err := vanguard.NewTranscoder([]*vanguard.Service{
		vanguard.NewServiceWithSchema(service, mux, vanguard.WithTypeResolver(dynamicpb.NewTypes(files))),
	})
	if err != nil {
		log.Fatal(err)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println("http://" + listener.Addr().String())
	var protocols http.Protocols
	protocols.SetHTTP1(true)
	protocols.SetUnencryptedHTTP2(true)
	log.Fatal((&http.Server{Handler: transcoder, Protocols: &protocols}).Serve(listener))
}

func text(m *message, field protoreflect.Name) string {
	return m.Get(m.Descriptor().Fields().ByName(field)).String()
}

// The file and what it imports, read again from bytes: the options are then the types that
// vanguard knows, not dynamic messages.
func reread(file protoreflect.FileDescriptor) (*protoregistry.Files, error) {
	set := new(descriptorpb.FileDescriptorSet)
	seen := map[string]bool{}
	var add func(protoreflect.FileDescriptor)
	add = func(f protoreflect.FileDescriptor) {
		if seen[f.Path()] {
			return
		}
		seen[f.Path()] = true
		for i := range f.Imports().Len() {
			add(f.Imports().Get(i).FileDescriptor)
		}
		set.File = append(set.File, protodesc.ToFileDescriptorProto(f))
	}
	add(file)
	bytes, err := proto.Marshal(set)
	if err != nil {
		return nil, err
	}
	read := new(descriptorpb.FileDescriptorSet)
	if err := proto.Unmarshal(bytes, read); err != nil {
		return nil, err
	}
	return protodesc.NewFiles(read)
}
