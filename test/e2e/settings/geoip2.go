/*
Copyright 2018 The Kubernetes Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package settings

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"

	"github.com/onsi/ginkgo/v2"
	"github.com/stretchr/testify/assert"

	appsv1 "k8s.io/api/apps/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/ingress-nginx/test/e2e/framework"
)

// The GeoIP2 database used by the test is shipped inside the e2e image instead of being
// downloaded from GitHub at run time (test/e2e-image/Makefile copies it next to the other
// test assets, the same way the OCSP fixtures are shipped). Downloading made the test fail
// whenever GitHub was slow or unreachable from the CI runners, which turned the e2e jobs red
// for reasons unrelated to the change under test.
//
// Source: https://github.com/maxmind/MaxMind-DB/blob/5a0be1c0320490b8e4379dbd5295a18a648ff156/test-data/GeoLite2-Country-Test.mmdb
// (CC BY-SA 3.0, see geoip2/README.md). Fetched once and pinned by the SHA256 below.
const (
	geoip2TestdataFile = "GeoLite2-Country-Test.mmdb"
	//nolint:gosec // not a credential: checksum of a public test fixture
	geoip2TestdataSHA256 = "cc6a453212072806d86d7f530eac0ed1aefdafb81eab13297fa21cd9457693f5"
)

// installGeoIP2DatabaseInIngressPod copies the bundled test database into the ingress
// controller pod at the given path. The content travels base64-encoded through `kubectl exec`
// (both images ship base64 and sha256sum) so that no ConfigMap, volume or registry is needed,
// and it is verified against geoip2TestdataSHA256 on both ends.
func installGeoIP2DatabaseInIngressPod(f *framework.Framework, path string) error {
	data, err := os.ReadFile(geoip2TestdataFile)
	if err != nil {
		return fmt.Errorf("reading bundled %s (is it copied into the e2e image by test/e2e-image/Makefile?): %w", geoip2TestdataFile, err)
	}
	sum := sha256.Sum256(data)
	if got := hex.EncodeToString(sum[:]); got != geoip2TestdataSHA256 {
		return fmt.Errorf("bundled %s has unexpected sha256 %s, want %s", geoip2TestdataFile, got, geoip2TestdataSHA256)
	}

	// base64 has no characters that are special to sh, so a single-quoted argument is safe.
	encoded := base64.StdEncoding.EncodeToString(data)
	out, err := f.ExecIngressPod(fmt.Sprintf(`sh -c "mkdir -p '%s' && printf %%s '%s' | base64 -d > '%s' && sha256sum '%s'"`,
		filepath.Dir(path), encoded, path, path))
	if err != nil {
		return fmt.Errorf("writing %s into the ingress pod: %w (output: %s)", path, err, out)
	}
	if !strings.Contains(out, geoip2TestdataSHA256) {
		return fmt.Errorf("%s written into the ingress pod but its sha256 does not match: %q", path, out)
	}
	return nil
}

var _ = framework.DescribeSetting("Geoip2", func() {
	f := framework.NewDefaultFramework("geoip2")

	host := "geoip2"

	ginkgo.BeforeEach(func() {
		f.NewEchoDeployment()
	})

	ginkgo.It("should include geoip2 line in config when enabled and db file exists", func() {
		edition := "GeoLite2-Country"

		err := f.UpdateIngressControllerDeployment(func(deployment *appsv1.Deployment) error {
			args := deployment.Spec.Template.Spec.Containers[0].Args
			args = append(args, "--maxmind-edition-ids="+edition)
			deployment.Spec.Template.Spec.Containers[0].Args = args
			_, err := f.KubeClientSet.AppsV1().Deployments(f.Namespace).Update(context.TODO(), deployment, metav1.UpdateOptions{})
			return err
		})
		assert.Nil(ginkgo.GinkgoT(), err, "updating ingress controller deployment flags")

		filename := fmt.Sprintf("/etc/ingress-controller/geoip/%s.mmdb", edition)
		// Shipped with the e2e image rather than downloaded; see the comment on geoip2TestdataFile.
		err = installGeoIP2DatabaseInIngressPod(f, filename)
		assert.Nil(ginkgo.GinkgoT(), err, fmt.Sprintln("error installing test geoip2 db", filename))

		f.UpdateNginxConfigMapData("use-geoip2", "true")
		f.WaitForNginxConfiguration(
			func(cfg string) bool {
				return strings.Contains(cfg, fmt.Sprintf("geoip2 %s", filename))
			})
	})

	ginkgo.It("should only allow requests from specific countries", func() {
		ginkgo.Skip("GeoIP test are temporarily disabled")

		disableSnippet := f.AllowSnippetConfiguration()
		defer disableSnippet()
		f.UpdateNginxConfigMapData("use-geoip2", "true")

		httpSnippetAllowingOnlyAustralia := `map $geoip2_city_country_code $blocked_country {
  default 1;
  AU 0;
}`
		f.UpdateNginxConfigMapData("http-snippet", httpSnippetAllowingOnlyAustralia)
		f.UpdateNginxConfigMapData("use-forwarded-headers", "true")

		f.WaitForNginxConfiguration(
			func(cfg string) bool {
				return strings.Contains(cfg, "map $geoip2_city_country_code $blocked_country")
			})

		configSnippet := `if ($blocked_country) {
  return 403;
}`

		annotations := map[string]string{
			"nginx.ingress.kubernetes.io/configuration-snippet": configSnippet,
		}

		f.EnsureIngress(framework.NewSingleIngress(host, "/", host, f.Namespace, framework.EchoService, 80, annotations))

		f.WaitForNginxConfiguration(
			func(cfg string) bool {
				return strings.Contains(cfg, "if ($blocked_country)")
			})

		// Should be blocked
		usIP := "8.8.8.8"
		f.HTTPTestClient().
			GET("/").
			WithHeader("Host", host).
			WithHeader("X-Forwarded-For", usIP).
			Expect().
			Status(http.StatusForbidden)

		// Shouldn't be blocked
		australianIP := "1.1.1.1"
		f.HTTPTestClient().
			GET("/").
			WithHeader("Host", host).
			WithHeader("X-Forwarded-For", australianIP).
			Expect().
			Status(http.StatusOK)
	})

	ginkgo.It("should up and running nginx controller using autoreload flag", func() {
		edition := "GeoLite2-Country"

		err := f.UpdateIngressControllerDeployment(func(deployment *appsv1.Deployment) error {
			args := deployment.Spec.Template.Spec.Containers[0].Args
			args = append(args, "--maxmind-edition-ids="+edition)
			deployment.Spec.Template.Spec.Containers[0].Args = args
			_, err := f.KubeClientSet.AppsV1().Deployments(f.Namespace).Update(context.TODO(), deployment, metav1.UpdateOptions{})
			return err
		})
		assert.Nil(ginkgo.GinkgoT(), err, "updating ingress controller deployment flags")

		filename := fmt.Sprintf("/etc/ingress-controller/geoip/%s.mmdb", edition)
		// Shipped with the e2e image rather than downloaded; see the comment on geoip2TestdataFile.
		err = installGeoIP2DatabaseInIngressPod(f, filename)
		assert.Nil(ginkgo.GinkgoT(), err, fmt.Sprintln("error installing test geoip2 db", filename))

		f.SetNginxConfigMapData(map[string]string{
			"use-geoip2":                   "true",
			"geoip2-autoreload-in-minutes": "5",
		})

		// Check Configmap Autoreload Patterns
		f.WaitForNginxConfiguration(
			func(cfg string) bool {
				return strings.Contains(cfg, fmt.Sprintf("geoip2 %s", filename)) &&
					strings.Contains(cfg, "auto_reload 5m;")
			},
		)

		// Check if Nginx could up, running and routing with auto_reload configs
		host := "ping.com"
		ing := framework.NewSingleIngress(host, "/", host, f.Namespace, framework.EchoService, 80, nil)
		f.EnsureIngress(ing)

		f.WaitForNginxServer(host,
			func(server string) bool {
				return strings.Contains(server, host) &&
					strings.Contains(server, `location "/"`)
			})

		f.HTTPTestClient().
			GET("/").
			WithHeader("Host", host).
			Expect().
			Status(http.StatusOK)
	})
})
