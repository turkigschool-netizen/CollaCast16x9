# CollaCast 16:9 — وسيط عرض CollaNote الأصلي بنسبة 16:9 عبر AirPlay

مشروع مفتوح المصدر ومجاني بالكامل يتيح تشغيل **CollaNote الأصلي** على الآيباد والكتابة بـ **Apple Pencil**، مع التقاط نافذة CollaNote المعايرة بنسبة **16:9** وإخراجها محليًا عبر **AirPlay Video (HLS)** إلى التلفزيون المدرسي بدون خوادم خارجية وبدون تعديل التلفزيون.

## لماذا لم يُستخدم المسار الإلكتروني (Safari)؟

1. رغم إضافة `getDisplayMedia()` في Safari 27 (iOS/iPadOS 27)، يرفض محرك WebKit إرسال أي `MediaStream` (`srcObject`) أو `MediaSource`/`ManagedMediaSource` عبر AirPlay بدون رابط HTTP خارجي ([WebKit Bug #281693](https://bugs.webkit.org/show_bug.cgi?id=281693)، و`MediaPlayerPrivateMediaStreamAVFObjC.mm`، ومدونة [WebKit MSE + AirPlay](https://webkit.org/blog/15036/how-to-use-media-source-extensions-with-airplay/)).
2. `blob:` URLs وService Workers لا تستطيع خدمة أجهزة AirPlay الخارجية على الشبكة، وإرسال الملاحظات لخادم سحابي ممنوع وفق قيود الخصوصية.
3. في iPadOS 27 (`FB23615646`)، أي نافذة تستخدم `UISceneAccessory.externalNonInteractive` تفقد الشاشة الخارجية فور لمس تطبيق CollaNote.

## كيف يعمل CollaCast 16:9؟

- **التقاط بالخلفية (ReplayKit Broadcast Extension):** لا يحتاج صلاحية `com.apple.developer.screen-recording` المدفوعة، ولا `App Groups`، ما يسمح بتوقيعه بحساب Apple ID مجاني.
- **قص 16:9 بدون تشويه (GPU CoreImage):** يقص منطقة نافذة CollaNote بدقة `16:9` متجانسة (`1920×1080` أو `1280×720`) دون تمديد للدوائر أو النصوص.
- **بث HLS محلي (`AVAssetWriter` fMP4 + `NWListener`) + `AVPlayer` AirPlay:** يعمل محليًا على Wi-Fi الآيباد ويستمر بالخلفية عند فتح CollaNote.

## البناء والتثبيت من Windows 11 بدون Mac وبدون اشتراك مطور

1. ارفع هذا المجلد إلى مستودع GitHub عام (مجاني).
2. من تبويب **Actions** شغّل **Build Unsigned iPadOS IPA** وحمّل ملف `CollaCast16x9-unsigned.ipa`.
3. ثبّته على الآيباد من Windows 11 عبر **SideStore** (الأفضل لأنه يجدّد التوقيع ذاتيًا على الآيباد كل 7 أيام دون كمبيوتر) أو **Sideloadly** باستخدام حساب Apple ID مجاني (تأكد من تفعيل `Developer Mode` على الآيباد).

## خطوات التشغيل داخل الفصل

1. فعّل **Windowed Apps** (أو Stage Manager) على الآيباد وافتح **CollaNote** في نافذة بنسبة `16:9` في أعلى الشاشة (استخدم زر **دليل محاذاة 16:9** داخل التطبيق للمطابقة الدقيقة).
2. افتح **CollaCast 16:9**، اضغط زر **بدء الالتقاط (الخطوة 1)** واختر `CollaCast 16:9 Broadcast`.
3. اضغط زر **AirPlay (الخطوة 2)** واختر تلفزيون الفصل، ثم انتقل إلى **CollaNote** واكتب بـ Apple Pencil.

## القيود الفيزيائية والنظامية المهمة

- **حساب Apple ID المجاني:** صلاحية التوقيع 7 أيام (يتم تجديدها لاسلكيًا عبر SideStore)، والحد الأقصى 3 تطبيقات جانبية.
- **تأخير البث (Latency):** بروتوكول `AVPlayer` AirPlay Video يفرض مخزن مزامنة (~1.5 إلى 4 ثوانٍ عادة) مقارنة بانعكاس الشاشة الفوري. يوفّر التطبيق **مؤقت قياس التأخير** لقياس التأخير الفعلي على تلفزيونك.
- **شبكة المدرسة:** يتطلب أن تسمح شبكة Wi-Fi باتصال التلفزيون بعنوان IP المحلي للآيباد (بدون Client Isolation) وأن يدعم التلفزيون تشغيل HLS عبر AirPlay Video.
