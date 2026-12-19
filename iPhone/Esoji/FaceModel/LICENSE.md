# FaceNet.mlpackage: licences

`FaceNet.mlpackage` is FaceNet (Inception-ResNet-v1) trained on VGGFace2, from facenet-pytorch, converted to Core ML
with 6-bit palettized weights by `scripts/convert-face-model.py`. Remove a Person uses it on the phone to tell faces
apart (`Index/FaceIdentity.swift`); it runs on the phone only and is bundled with the app.

- Code and weights: facenet-pytorch, https://github.com/timesler/facenet-pytorch (MIT, below). Its weights
  (`20180402-114759-vggface2.pt`, release v2.2.9) are ported from David Sandberg's facenet,
  https://github.com/davidsandberg/facenet (MIT, below), model 20180402-114759.
- Training data: VGGFace2 (Cao, Shen, Xie, Parkhi, Zisserman, "VGGFace2: A dataset for recognising faces across pose
  and age", FG 2018). Its page said: "The VGGFace2 dataset is available to download for commercial/research purposes
  under a Creative Commons Attribution-ShareAlike 4.0 International License. The copyright remains with the original
  owners of the image." (http://web.archive.org/web/20190623094708/http://www.robots.ox.ac.uk:80/~vgg/data/vgg_face2/;
  the current page, https://www.robots.ox.ac.uk/~vgg/data/vgg_face2/, no longer offers the download.) davidsandberg's
  README asks users of the models to "give proper credit to those providing the training dataset as well".

## facenet-pytorch

MIT License

Copyright (c) 2019 Timothy Esler

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## davidsandberg/facenet

MIT License

Copyright (c) 2016 David Sandberg

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
