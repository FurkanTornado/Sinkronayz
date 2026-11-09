# Sinkronayz

macOS sistem sesini iki farklı fiziksel çıkışta çalan, her çıkışa bağımsız **0–1000 ms** ek PCM gecikmesi, **üç bant EQ** ve bağımsız **Low-Pass** uygulayan yerel SwiftUI uygulaması. T01–T03 MVP ve T06 bağımsız EQ işlevi tamamlandı; kullanıcı temel playback, senkronizasyon ve EQ işlevlerini manuel olarak doğrulayıp kabul ettiğini bildirdi.

## Yerel derleme ve açılış

macOS 14.2+ ve macOS SDK içeren Xcode gerekir. Proje kökünde:

```sh
xcodebuild -project Sinkronayz.xcodeproj -scheme Sinkronayz -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/Sinkronayz.app
```

Release için `-configuration Release` kullanın; uygulama `build/Build/Products/Release/Sinkronayz.app` altında oluşur. Xcode’da `Sinkronayz` scheme’iyle de çalıştırabilirsiniz. Mevcut `com.sinkronayz.app` kimliği ve yerel ad hoc imza kullanılır; ücretli geliştirici hesabı veya ek ses sürücüsü gerekmez.

## Kullanım

1. MacBook hoparlörü ve bağlı Bluetooth/USB hoparlör gibi **iki farklı fiziksel aygıt** seçin. Aggregate ve Multi-Output aygıtlar listelenmez. İkiden az çıkış varsa Başlat kullanılamaz.
2. Her çıkışın **Eklenen gecikme** slider’ını, milisaniye alanını veya −1/+1 düğmelerini kullanın. Alan 0–1000 arasında tam sayı kabul eder; Enter veya odak kaybında geçerli değer kaydedilir, Escape düzenlemeyi iptal eder. Değerler birinci/ikinci çıkış yuvasına aittir; aygıtı değiştirince o yuvanın ayarı korunur. Kalıcı aygıt profili kaydedilmez.
3. Her çıkışta **Bass: −6…+6 dB**, **Mid ve Treble: −12…+6 dB** aralıklarını 1 dB adımlarla bağımsız ayarlayın. **EQ açık** anahtarı yalnızca o çıkışı etkiler; kapatmak bantları saklayarak filtreyi bypass eder, yeniden açmak aynı ayarları kullanır. **Flat (sıfırla)** EQ'yu açıp üç bandı 0 dB yapar. EQ ayarları da çıkış yuvasında korunur.
4. Her çıkışta **Low-Pass** anahtarı filtreyi açıp kapatır; kesim slider’ı 60–400 Hz arasında 5 Hz adımlarla çalışır. Kapalıyken seçilen frekans saklanır; ayar diğer çıkışı ve EQ’yu değiştirmez. Filtre yüksek frekansları azaltır.
5. **Başlat** ile çalmayı başlatın. macOS isterse **sistem sesi kaydı** iznini verin. İzin reddedildiyse Sistem Ayarları → Gizlilik ve Güvenlik içindeki ilgili ses kaydı bölümünü kontrol edin. Mikrofon veya ekran görüntüsü yakalama izni kullanılmaz.
6. Normal sistem çıkışını kullanan tarayıcı/oynatıcıda ses açın. **İstenen** kayıtlı istektir; sürüklerken **Önizleme** gösterilir. **Uygulanan** yalnızca motor başarılı başlangıcı doğruladığında görünür: gecikmede etkili ms, EQ ve Low-Pass için onaylanmış açık/kapalı durum ve etkin değerler. Geçişte, dururken veya hatada `—` olur.
7. Slider bırakılınca ayar motora iletilir; klavye/erişilebilirlik adımları 300 ms boyunca birleştirilir. Çalarken güvenli durdurma → temizleme → yeniden başlatma nedeniyle kısa ses kesintisi olur. Dururken seçilen değer sonraki Başlat'ta uygulanır. Başarısızlıkta istek korunur ve hata gösterilir; aygıt/izni kontrol edip tekrar Başlat'ı deneyin.
8. Aygıt değiştirmeden önce Sinkronayz içindeki **Durdur**'a basın; kaynak müziği duraklatmak motoru durdurmaz. Durdur veya uygulamadan çıkış yakalama kaynaklarını bırakıp normal ses yolunu geri açar; Stop/Start aynı oturumdaki istenen gecikme, EQ ve Low-Pass ayarlarını korur. Hata sonrasında aygıt seçimini, EQ ve Low-Pass kontrollerini açmak için Durdur kullanın. **Yenile** aygıt listesini günceller.

Eklenen gecikme, aygıtın doğal gecikmesinden ayrıdır ve Bluetooth gecikmesini azaltmaz: erken duyulan çıkışı bekletir. Motorun ortak başlangıç tamponu da ek gecikmeden ayrıdır. Slider değeri toplam akustik gecikme veya eşitleme doğruluğu ölçümü değildir.

Yüksek EQ artırımları, özellikle yüksek seviyeli seste **hard clipping ve bozulma** oluşturabilir. Otomatik headroom telafisi yoktur; artırılmış EQ için bozulmasız çalma garantisi verilmez. EQ için Bypass ve Flat nötrdür; Low-Pass bağımsız çalışır.

## MVP sınırları ve doğrulama

Tek process tap, ortak sınırlı PCM tamponu, bağımsız çıkışlar, sinc örnekleme dönüşümü ve temel saat kayması yönetimi kullanılır. Sistem varsayılan çıkışı ve aygıt örnekleme hızları değiştirilmez. Seçili aygıt/akış kaybolursa motor hata vererek güvenle durur; otomatik yeniden bağlanmaz. Otomatik eşitleme, mikrofon kalibrasyonu, kesintisiz ayar geçişi ve kalıcı tercihler yoktur. Korumalı içerik veya özel çıkış kullanan uygulamalar için evrensel uyumluluk garantisi verilmez.

Mevcut proje doğrulama kayıtları Debug/Release derlemeleri, statik analiz, sanitizer ve otomatik yazılım regresyonlarının geçtiğini bildiriyor. Kullanıcı temel playback, senkronizasyon ve EQ işlevlerini manuel doğrulayıp kabul ettiğini bildirdi. Bu görev sırasında agent bu donanım/akustik kabulünü veya GUI etkileşimlerini bağımsız olarak tekrarlamadı; otomatik kontroller de yeniden çalıştırılmadı. Ayrı bir T06 Final Audit yapılmış sayılmaz. Kullanıcının önceki 224/0 ms ile bildirdiği yaklaşık 20 dakikalık MVP dinleme sonucu nitel kanıttır; akustik ölçüm değildir ve evrensel varsayılan sayılmaz.

Bu README, uygulamanın kullanıcıya dönük kurulumunu, kullanımını ve MVP sınırlarını özetler.
