package worker

import (
	"dev.shisheng.homoproxy/gateway/api"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"
)

type tracedEngine interface {
	StartTraced(string, *api.RouteBook) error
}

func encodeTraced(config string, book *api.RouteBook) ([]byte, error) {
	if len(config) > maxConfig || proto.Size(book) > maxRouteBook {
		return nil, ErrTooLarge
	}
	if config == "" || book == nil {
		return nil, ErrConfig
	}
	body, err := proto.Marshal(&api.TracedConfig{Config: config, Book: book})
	if err != nil {
		clear(body)
		return nil, ErrConfig
	}
	if len(body) > maxTraced {
		clear(body)
		return nil, ErrTooLarge
	}
	return body, nil
}

// The endpoints are two instances of the same binary. Require exactly one
// config and one book. Check the encoded field lengths before allocating
// nested messages, since Protobuf normally merges duplicate message fields.
func tracedBounds(data []byte) byte {
	if len(data) > maxTraced {
		return tooLarge
	}
	var config, book bool
	for len(data) != 0 {
		field, kind, n := protowire.ConsumeTag(data)
		if n < 0 || kind != protowire.BytesType {
			return rejected
		}
		data = data[n:]
		value, size := protowire.ConsumeBytes(data)
		if size < 0 {
			return rejected
		}
		switch {
		case field == 1 && !config && len(value) > 0:
			if len(value) > maxConfig {
				return tooLarge
			}
			config = true
		case field == 2 && !book:
			if len(value) > maxRouteBook {
				return tooLarge
			}
			book = true
		default:
			return rejected
		}
		data = data[size:]
	}
	if !config || !book {
		return rejected
	}
	return success
}

func applyTraced(core packetEngine, body []byte) byte {
	target, ok := core.(tracedEngine)
	if !ok {
		return rejected // never silently install an untraced configuration
	}
	if code := tracedBounds(body); code != success {
		return code
	}
	var change api.TracedConfig
	opts := proto.UnmarshalOptions{RecursionLimit: 8, DiscardUnknown: true}
	if err := opts.Unmarshal(body, &change); err != nil || change.Book == nil {
		return rejected
	}
	if err := target.StartTraced(change.Config, change.Book); err != nil {
		return rejected // disclosure-safe, including third-party parser errors
	}
	return success
}
