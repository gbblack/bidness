package server

import (
	"net/http"
	"reflect"
	"strconv"

	"github.com/danielgtaylor/huma/v2"
	"github.com/danielgtaylor/huma/v2/adapters/humachi"
	"github.com/go-chi/chi/v5"
)

// Huma is used only to describe the API. Huma reads the endpoint descriptions below and serves the spec at
// /openapi.json (and .yaml) and a browsable reference at /docs.
func newDocs(router chi.Router) huma.API {
	config := huma.DefaultConfig("Bidness API", "0.1.0")
	config.Info.Description = "Read API for the Bidness book catalogue. " +
		"Endpoints are grouped by router; each summary names the frontend view it serves."
	config.CreateHooks = nil
	return humachi.New(router, config)
}

type endpoint struct {
	ID          string
	Method      string
	Path        string
	Tag         string
	Summary     string
	Description string
	Params      []param
	// Response is a zero value of the JSON body returned on success
	Response any
	// Errors lists the error statuses the handler can return
	Errors []int
}

type param struct {
	Name        string
	In          string // "path" or "query"
	Description string
	Required    bool
	Example     any
	// Type is a zero value of the parameter's Go type
	Type any
}

// document adds an endpoint to the spec without registering a handler.
func document(api huma.API, e endpoint) {
	oapi := api.OpenAPI()
	schemas := oapi.Components.Schemas

	op := &huma.Operation{
		OperationID: e.ID,
		Method:      e.Method,
		Path:        e.Path,
		Tags:        []string{e.Tag},
		Summary:     e.Summary,
		Description: e.Description,
		Responses:   map[string]*huma.Response{},
	}

	for _, p := range e.Params {
		op.Parameters = append(op.Parameters, &huma.Param{
			Name:        p.Name,
			In:          p.In,
			Description: p.Description,
			Required:    p.Required || p.In == "path",
			Example:     p.Example,
			Schema:      schemas.Schema(reflect.TypeOf(p.Type), true, p.Name),
		})
	}

	op.Responses[strconv.Itoa(http.StatusOK)] = &huma.Response{
		Description: http.StatusText(http.StatusOK),
		Content: map[string]*huma.MediaType{
			"application/json": {
				Schema: schemas.Schema(reflect.TypeOf(e.Response), true, e.ID+"-response"),
			},
		},
	}

	for _, status := range e.Errors {
		op.Responses[strconv.Itoa(status)] = &huma.Response{
			Description: http.StatusText(status),
			Content: map[string]*huma.MediaType{
				"text/plain": {Schema: &huma.Schema{Type: huma.TypeString}},
			},
		}
	}

	oapi.AddOperation(op)
}
