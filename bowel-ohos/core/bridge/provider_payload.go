package bridge

import (
	"fmt"
	"os"

	"github.com/metacubex/mihomo/common/convert"
	mihomoyaml "github.com/metacubex/mihomo/common/yaml"
	"github.com/oboo/moho/internal/core"
)

// inlineLocalProviders keeps OHOS off the restricted file watcher. Bowel already
// owns subscription updates and reloads the config after replacing their files.
func inlineLocalProviders(refs []core.ProviderRef) error {
	for i := range refs {
		if refs[i].Payload != nil {
			continue
		}
		data, err := os.ReadFile(refs[i].Path)
		if err != nil {
			return fmt.Errorf("provider %s: %w", refs[i].ID, err)
		}
		var schema struct {
			Proxies []map[string]any `yaml:"proxies"`
		}
		// Use the same YAML/link conversion order as mihomo's provider parser.
		if err := mihomoyaml.Unmarshal(data, &schema); err != nil {
			payload, convertErr := convert.ConvertsV2Ray(data)
			if convertErr != nil {
				return fmt.Errorf("provider %s: %w; %w", refs[i].ID, err, convertErr)
			}
			schema.Proxies = payload
		}
		if schema.Proxies == nil {
			return fmt.Errorf("provider %s: file must have a `proxies` field", refs[i].ID)
		}
		refs[i].Payload = schema.Proxies
	}
	return nil
}
